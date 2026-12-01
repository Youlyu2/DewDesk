#!/usr/bin/env python3
"""Dewdesk 自主工作（autopilot）: a task board that headless Claude Code works
through on its own while the owner's remaining usage stays above a threshold.

Safety model, in order of strength:
  1. Every task runs in its own git worktree under the state directory, on a
     local branch `dewdesk-auto/<id>`. The owner's checkout is never touched.
  2. A PreToolUse hook (`guard`) is installed for every run. It denies file
     edits outside the worktree, any MCP tool, and any shell command that could
     reach something shared or in production (push, deploy, publish, remote
     shells, sending messages, writes to remote APIs or databases, ...). Those
     commands are queued as confirmations; the owner approves or denies them in
     the app, and only an exact approved command is let through afterwards.
  3. Runs use `--permission-mode dontAsk` with an explicit tool list, no MCP
     servers and no skills/slash commands.
  4. The agent is told all of the above and asked to stop and ask instead.

The Dewdesk app writes config.json (enabled, min_remaining_percent) and starts
`run` while the feature is on; `run` exits on its own when it is turned off or
the app goes away. Everything else here is plumbing the app and tests call.

  run       scheduling loop (started by the app)
  tick      one scheduling pass, then exit
  add       put a task on the board
  list      print the board as JSON
  update    pause / resume / accept / retry / remove a task
  approve / deny   decide a queued confirmation
  request-confirmation   (for the agent) queue an action that needs the owner
  usage     print the last known usage, or --probe for a fresh reading
  config    print or change config.json
  guard     the PreToolUse hook (internal)
"""
from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import json
import os
import queue
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

APP_DIR = Path(os.environ.get("VW_APP_DIR", Path.home() / "Library/Application Support/VirtualWorkplace"))
DEFAULT_STATE = APP_DIR / "Autopilot"
SCRIPT = Path(__file__).resolve()
APPLE_EPOCH = 978307200

DEFAULT_CONFIG = {
    "enabled": False,
    "min_remaining_percent": 50,
    "max_rounds": 6,
    "round_timeout_minutes": 60,
    "probe_interval_minutes": 10,
    "model": None,
    "claude_path": None,
    "visitors": True,
}
THRESHOLDS = [10, 20, 30, 40, 50, 60, 70, 80, 90]
RUNNABLE = ("queued", "working")
STATUS_LABELS = {
    "queued": "排队中", "working": "推进中", "running": "正在做", "needs_confirmation": "待你确认",
    "review": "待验收", "blocked": "卡住了", "failed": "失败", "paused": "已暂停", "accepted": "已验收",
}
USAGE_MAX_AGE = 30 * 60
MAX_TEXT = 4000
NOTE_PREFIX = "auto-"


# ----------------------------------------------------------------------------- small helpers

def now() -> float:
    return time.time()


def iso(ts: float | None = None) -> str:
    return dt.datetime.fromtimestamp(ts if ts is not None else now()).astimezone().isoformat(timespec="seconds")


def atomic_write(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def write_json(path: Path, value) -> None:
    atomic_write(path, json.dumps(value, ensure_ascii=False, indent=1, sort_keys=True).encode())


def read_json(path: Path, default):
    try:
        data = path.read_bytes()
    except FileNotFoundError:
        return default
    if len(data) > 8 * 1024 * 1024:
        raise SystemExit(f"{path} is too large")
    return json.loads(data)


class Paths:
    def __init__(self, root: Path):
        self.root = root
        self.config = root / "config.json"
        self.tasks = root / "tasks.json"
        self.usage = root / "usage.json"
        self.status = root / "status.json"
        self.lock = root / "tasks.lock"
        self.runner_lock = root / "runner.lock"
        self.reports = root / "reports"
        self.worktrees = root / "worktrees"
        self.logs = root / "logs"
        self.probe_cwd = root / "probe"
        self.notes = Path(os.environ.get("DEWDESK_NOTES", APP_DIR / "pending-notes.json"))
        self.notes_lock = root / "notes.lock"


@contextmanager
def file_lock(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


# ----------------------------------------------------------------------------- config / board

def load_config(p: Paths) -> dict:
    raw = read_json(p.config, {})
    cfg = dict(DEFAULT_CONFIG)
    if isinstance(raw, dict):
        cfg.update({k: v for k, v in raw.items() if k in DEFAULT_CONFIG})
    if cfg["min_remaining_percent"] not in THRESHOLDS:
        cfg["min_remaining_percent"] = DEFAULT_CONFIG["min_remaining_percent"]
    cfg["max_rounds"] = max(1, min(30, int(cfg.get("max_rounds") or 6)))
    return cfg


def save_config(p: Paths, change) -> dict:
    with file_lock(p.lock):
        raw = read_json(p.config, {})
        raw = raw if isinstance(raw, dict) else {}
        change(raw)
        write_json(p.config, raw)
    return load_config(p)


def load_tasks(p: Paths) -> list[dict]:
    raw = read_json(p.tasks, {"tasks": []})
    tasks = raw.get("tasks") if isinstance(raw, dict) else None
    if not isinstance(tasks, list):
        raise SystemExit(f"{p.tasks} is malformed; refusing to touch it")
    return tasks


def save_tasks(p: Paths, tasks: list[dict]) -> None:
    write_json(p.tasks, {"tasks": tasks, "version": 1})


@contextmanager
def board(p: Paths):
    """Locked read-modify-write of the task board."""
    with file_lock(p.lock):
        tasks = load_tasks(p)
        yield tasks
        save_tasks(p, tasks)


def find(tasks: list[dict], task_id: str) -> dict:
    for t in tasks:
        if t["id"] == task_id:
            return t
    raise SystemExit(f"no such task: {task_id}")


def clean(text: str | None, limit: int = MAX_TEXT) -> str:
    text = (text or "").replace("\r\n", "\n").strip()
    return text if len(text) <= limit else text[: limit - 1] + "…"


def git(repo: str | Path, *args: str, timeout: float = 60) -> subprocess.CompletedProcess:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, timeout=timeout,
                          env=env, stdin=subprocess.DEVNULL)


def repo_root(path: str) -> str:
    r = git(Path(path).expanduser(), "rev-parse", "--show-toplevel")
    if r.returncode != 0:
        raise SystemExit(f"not a git repository: {path}")
    return str(Path(r.stdout.strip()).resolve())


def new_task(title: str, detail: str, repo: str, base: str | None, priority: int = 1) -> dict:
    tid = dt.datetime.now().strftime("%m%d-") + uuid.uuid4().hex[:6]
    return {
        "id": tid, "title": clean(title, 120), "detail": clean(detail), "repo": repo_root(repo),
        "base_ref": base or "HEAD", "status": "queued", "priority": priority,
        "created_at": iso(), "updated_at": iso(), "rounds": 0, "cost_usd": 0.0, "failures": 0,
        "branch": None, "worktree": None, "base_commit": None, "session_id": None,
        "last_summary": None, "last_result": None, "confirmations": [], "owner_notes": [],
    }


# ----------------------------------------------------------------------------- usage

def remaining_percent(usage: dict | None, at: float | None = None) -> int | None:
    """Percent of the tighter of the 5-hour and 7-day windows still unused;
    None when no fresh reading exists."""
    if not usage:
        return None
    at = at if at is not None else now()
    observed = usage.get("observed_at")
    if not isinstance(observed, (int, float)) or at - observed > USAGE_MAX_AGE:
        return None
    if usage.get("status") not in (None, "allowed", "allowed_warning"):
        return 0
    used = []
    for key in ("five_hour", "seven_day"):
        window = usage.get(key)
        if isinstance(window, dict) and isinstance(window.get("utilization"), (int, float)):
            # A window that has already reset since the reading is fully available again.
            resets = window.get("resets_at")
            if isinstance(resets, (int, float)) and resets <= at:
                continue
            used.append(float(window["utilization"]))
    if not used:
        return None
    return max(0, min(100, int(round(100 - 100 * max(used)))))


def usage_from_event(event: dict) -> dict | None:
    if event.get("type") != "rate_limit_event":
        return None
    info = event.get("rate_limit_info") or {}
    windows = info.get("unifiedWindows") or {}
    out = {"observed_at": now(), "status": info.get("status")}
    for key in ("five_hour", "seven_day"):
        w = windows.get(key)
        if isinstance(w, dict) and isinstance(w.get("utilization"), (int, float)):
            out[key] = {"utilization": float(w["utilization"]), "resets_at": w.get("resetsAt")}
    # Older CLIs report only the window that is currently binding.
    kind = info.get("rateLimitType")
    if kind in ("five_hour", "seven_day") and kind not in out and isinstance(info.get("utilization"), (int, float)):
        out[kind] = {"utilization": float(info["utilization"]), "resets_at": info.get("resetsAt")}
    return out if ("five_hour" in out or "seven_day" in out) else None


def record_usage(p: Paths, usage: dict, source: str) -> None:
    usage = dict(usage, source=source)
    write_json(p.usage, usage)


def search_path() -> str:
    extra = [str(Path.home() / ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
             "/usr/sbin", "/sbin"]
    parts = [x for x in os.environ.get("PATH", "").split(":") if x]
    for d in extra:
        if d not in parts:
            parts.append(d)
    return ":".join(parts)


_login_path: str | None = None


def login_path() -> str:
    """The owner's login-shell PATH, so builds find the same tools as in Terminal."""
    global _login_path
    if _login_path is None:
        shell = os.environ.get("SHELL") or "/bin/zsh"
        try:
            r = subprocess.run([shell, "-lc", 'printf "%s" "$PATH"'], capture_output=True, text=True, timeout=10,
                               stdin=subprocess.DEVNULL)
            got = r.stdout.strip().splitlines()[-1] if r.stdout.strip() else ""
        except Exception:
            got = ""
        base = search_path().split(":")
        merged = [x for x in got.split(":") if x.startswith("/")] + base
        _login_path = ":".join(dict.fromkeys(merged))
    return _login_path


def claude_binary(cfg: dict) -> str:
    if cfg.get("claude_path") and Path(cfg["claude_path"]).exists():
        return cfg["claude_path"]
    found = shutil.which("claude", path=search_path())
    if not found:
        raise RuntimeError("找不到 claude 命令（可在 config.json 设置 claude_path）")
    return found


def probe_usage(p: Paths, cfg: dict) -> dict | None:
    """One tiny Haiku call; its rate_limit_event carries the subscription windows."""
    p.probe_cwd.mkdir(parents=True, exist_ok=True)
    cmd = [claude_binary(cfg), "-p", "--model", "haiku", "--output-format", "stream-json", "--verbose",
           "--no-session-persistence", "--tools", "", "--setting-sources", "project",
           "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}', "--disable-slash-commands"]
    try:
        r = subprocess.run(cmd, input="Reply with: ok", capture_output=True, text=True, timeout=120,
                           cwd=p.probe_cwd, env=dict(os.environ, PATH=search_path()))
    except Exception:
        return None
    for line in r.stdout.splitlines():
        try:
            usage = usage_from_event(json.loads(line))
        except ValueError:
            continue
        if usage:
            record_usage(p, usage, "probe")
            return usage
    return None


# ----------------------------------------------------------------------------- guard

TEMP_ROOTS = ("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/", "/dev/null")

# Anything here can reach shared or production systems. It is denied and queued
# for the owner; an exact approved command is allowed afterwards.
PRODUCTION_PATTERNS: list[tuple[str, str]] = [
    (r"\bgit\b[^|;&]*\s(push|send-email|request-pull)\b", "推送或发送 git 提交到远端"),
    (r"\bgit\b[^|;&]*\sremote\s+(add|set-url|remove|rm|rename)\b", "修改 git 远端"),
    (r"\bgit\b[^|;&]*\sconfig\s+--(global|system)\b", "修改全局 git 配置"),
    (r"\bgit\b[^|;&]*\sworktree\s+(remove|prune|move)\b", "移动或删除 worktree"),
    (r"\bgh\s+(pr\s+(create|merge|close|edit|comment|review|ready|reopen)|release|repo\s+(create|delete|edit|rename|fork|archive)"
     r"|workflow\s+(run|enable|disable)|run\s+(rerun|cancel|delete)|issue\s+(create|close|comment|edit|delete|reopen)"
     r"|secret|variable|gist\s+create|label\s+(create|edit|delete))\b", "在 GitHub 上创建或修改内容"),
    (r"\bgh\s+api\b.*(\s-X\s*|--method\s*|\s-f\s|\s-F\s|--field|--raw-field|--input)", "通过 GitHub API 写入"),
    (r"\b(kubectl|helm|terraform|pulumi|ansible|ansible-playbook|serverless|sls|vercel|netlify|flyctl|heroku|firebase"
     r"|cdk|eksctl|aws|gcloud|az|doctl|wrangler)\b", "云平台或部署工具"),
    (r"\bdocker\s+(push|login)\b|\bdocker\s+(compose\s+)?.*\s--context\b", "推送镜像或操作远端 Docker"),
    (r"\b(npm|yarn|pnpm|bun)\s+(publish|unpublish|deprecate|dist-tag|owner|access|login)\b", "发布包"),
    (r"\b(cargo\s+publish|twine\s+upload|gem\s+push|pod\s+trunk|poetry\s+publish|flit\s+publish|fastlane)\b"
     r"|\bxcrun\s+(altool|notarytool)\b", "发布包或提交应用"),
    (r"\b(ssh|scp|sftp|rsync|mosh|telnet|ftp)\b", "连接远端机器"),
    (r"\b(mysql|psql|mongo|mongosh|redis-cli|sqlcmd|clickhouse-client|cqlsh)\b", "操作数据库"),
    (r"\b(lark-cli|bytedcli|gdpa-cli|bits|tce|tcc|bytefaas|faas|doas|merlin|hdfs|oncall-cli|argos)\b", "公司内部平台或消息工具"),
    (r"\b(sudo|launchctl|pmset|osascript|security|systemsetup|networksetup|csrutil|spctl)\b", "系统级操作"),
    (r"\bdefaults\s+(write|delete)\b", "修改系统偏好"),
    (r"\b(crontab)\b", "修改定时任务"),
    (r"\bclaude\b\s+(mcp|config|plugin|update)\b", "修改 Claude 配置"),
]
REMOTE_WRITE = re.compile(r"\b(curl|wget|http|https|xh)\b")
WRITE_FLAGS = re.compile(r"(\s-X\s*(POST|PUT|PATCH|DELETE)\b|--request\s+(POST|PUT|PATCH|DELETE)\b|\s-d\s|--data\b"
                         r"|\s-F\s|--form\b|--upload-file\b|\s-T\s|--post-data|--post-file|--method[= ](POST|PUT|PATCH|DELETE)"
                         r"|\b(POST|PUT|PATCH|DELETE)\s+https?://)", re.I)
LOCAL_URL = re.compile(r"https?://(localhost|127\.0\.0\.1|\[::1\]|0\.0\.0\.0)([:/]|\s|$)")
MUTATING = re.compile(r"(^|[\s;&|(])(rm|rmdir|mv|cp|ln|chmod|chown|chflags|touch|mkdir|tee|truncate|dd|install|unlink"
                      r"|trash|sed\s+-i|perl\s+-[a-z]*i)\b|>{1,2}\s*[^&\s]")


def _inside(path: str, roots: list[str]) -> bool:
    for root in roots:
        root = root.rstrip("/")
        if path == root or path.startswith(root + "/"):
            return True
    return False


def _resolve(raw: str, cwd: str) -> str:
    expanded = os.path.expanduser(raw)
    if not os.path.isabs(expanded):
        expanded = os.path.join(cwd, expanded)
    return os.path.realpath(expanded)


READ_ONLY_ROOTS = ("/usr", "/bin", "/sbin", "/System", "/Library/Developer", "/Library/Frameworks", "/opt/homebrew",
                   "/Applications", "/dev", "/etc", "/private/etc", "/nix")
# Anything that runs a string as code. Quoted text is only ignored when none
# of these appear, so `bash -c 'git push'` is still seen.
EXEC_WRAPPERS = re.compile(r"\b(ba|z|da|k|fi)?sh\s+(-[a-z]*c|<)|\beval\b|\bxargs\b|\bexec\b|\bsource\b|(^|[;&|]\s*)\.\s"
                           r"|\b(python[0-9.]*|node|perl|ruby|php|osascript|swift|deno|bun)\s+(-[a-z]*[ce]\b|-$|-\s)"
                           r"|\$\(|`|<\(")
SHELL_PUNCT = set(";&|<>()`$")


DATA_COMMANDS = {"grep", "egrep", "fgrep", "rg", "ag", "echo", "printf", "cat", "git", "sed", "awk", "find", "ls",
                 "head", "tail", "wc", "sort", "uniq", "cut", "tr", "jq", "test", "[", "cd", "true", "mkdir", "touch"}


def _data_only(command: str) -> bool:
    """True when every command in a pipeline/list starts with a bare, known
    command whose quoted arguments are data (messages, patterns, text)."""
    for segment in re.split(r"&&|\|\||[;|\n]", _strip_quoted_raw(command)):
        words = segment.strip().split()
        while words and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=\S*", words[0]):
            words.pop(0)
        if words and words[0] not in DATA_COMMANDS:
            return False
    return True


def _strip_quoted(command: str) -> str:
    return _strip_quoted_raw(command) if _data_only(command) else command


def _strip_quoted_raw(command: str) -> str:
    """Drop heredoc bodies and the contents of quoted strings: commit
    messages, grep patterns and echo text are data, not commands."""
    command = re.sub(r"<<-?\s*(['\"]?)(\w+)\1.*?\n(.*?\n)?\s*\2\s*$", "<<HEREDOC", command, flags=re.S | re.M)
    return re.sub(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"", "''", command)


def _is_own_request(command: str) -> bool:
    """`python3 <this script> request-confirmation ...` and nothing else."""
    if "\n" in command or EXEC_WRAPPERS.search(command):
        return False
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        tokens = list(lexer)
    except ValueError:
        return False
    if any(t and set(t) <= SHELL_PUNCT for t in tokens):
        return False
    return (len(tokens) >= 3 and Path(tokens[0]).name.startswith("python")
            and os.path.realpath(tokens[1]) == str(SCRIPT) and tokens[2] == "request-confirmation")


def guard_decision(tool: str, tool_input: dict, worktree: str, repo: str, approved: set[str],
                   cwd: str | None = None) -> tuple[str, str, tuple[str, str] | None]:
    """→ (decision, reason, request). decision is "allow" or "deny"; request is
    (exact action, what kind of action) to queue for the owner, or None."""
    worktree = os.path.realpath(worktree)
    repo = os.path.realpath(repo)
    cwd = cwd or worktree
    writable = [worktree] + [os.path.realpath(t) for t in TEMP_ROOTS if t != "/dev/null"]
    if tool.startswith("mcp__"):
        return "deny", "自主工作不使用 MCP 工具；需要的话写进汇报，由主人决定。", None
    if tool in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        raw = tool_input.get("file_path") or tool_input.get("notebook_path") or ""
        if not raw:
            return "deny", "缺少文件路径。", None
        path = _resolve(raw, cwd)
        if _inside(path, writable):
            return "allow", "", None
        return "deny", f"只能修改副本 {worktree} 里的文件，{path} 在副本之外。", None
    if tool != "Bash":
        return "allow", "", None
    command = (tool_input.get("command") or "").strip()
    if command in approved or _is_own_request(command):
        return "allow", "", None
    if f"{SCRIPT} request-confirmation" in command:
        return "deny", "请单独运行这条 request-confirmation 命令：不要加管道、重定向、分号或其它命令。", None
    scan = command if EXEC_WRAPPERS.search(command) else _strip_quoted(command)
    flat = " " + re.sub(r"\s+", " ", scan) + " "
    for pattern, label in PRODUCTION_PATTERNS:
        if re.search(pattern, flat):
            return ("deny", f"「{label}」可能影响线上或共享环境，已排队等主人确认。不要换别的方式绕过；"
                    "先做其它部分，结束时写 STATUS: needs_confirmation。", (command, label))
    if REMOTE_WRITE.search(flat) and WRITE_FLAGS.search(" " + command + " ") and not LOCAL_URL.search(command):
        return ("deny", "向远端服务写数据需要主人确认，已排队。先做其它部分，结束时写 STATUS: needs_confirmation。",
                (command, "向远端服务写数据"))
    home = str(Path.home())
    if repo != worktree and (repo in command or repo in command.replace("~", home)):
        return "deny", f"不要在原仓库 {repo} 里操作，只在副本 {worktree} 里工作。", None
    if MUTATING.search(flat):
        for token in re.findall(r"(?:(?<=[\s=\"'(])|^)(~?/[^\s\"';|&)]+)", command):
            path = _resolve(token, cwd)
            if _inside(path, writable) or _inside(path, list(READ_ONLY_ROOTS)):
                continue
            return "deny", f"这条命令会改动副本之外的 {path}；只能改副本 {worktree} 和临时目录。", None
    return "allow", "", None


def queue_confirmation(p: Paths, task_id: str, command: str, reason: str, tool: str = "Bash") -> dict | None:
    with board(p) as tasks:
        task = next((t for t in tasks if t["id"] == task_id), None)
        if task is None:
            return None
        for c in task["confirmations"]:
            if c["command"] == command and c["state"] == "pending":
                return c
        entry = {"id": uuid.uuid4().hex[:8], "command": clean(command, 2000), "reason": clean(reason, 600),
                 "tool": tool, "state": "pending", "requested_at": iso(), "decided_at": None}
        task["confirmations"].append(entry)
        task["updated_at"] = iso()
        return entry


def cmd_guard(a) -> int:
    """PreToolUse hook. Fails closed: anything unexpected blocks the tool."""
    p = Paths(Path(a.state_dir))
    try:
        event = json.loads(sys.stdin.read() or "{}")
        tool = event.get("tool_name") or ""
        tool_input = event.get("tool_input") or {}
        with file_lock(p.lock):
            task = next((t for t in load_tasks(p) if t["id"] == a.task), None)
        if task is None:
            raise RuntimeError("unknown task")
        approved = {c["command"] for c in task["confirmations"] if c["state"] == "approved"}
        decision, reason, request = guard_decision(tool, tool_input, a.worktree, task["repo"], approved,
                                                   event.get("cwd"))
        if request is not None:
            queue_confirmation(p, a.task, request[0], request[1])
        if decision == "allow":
            return 0
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                 "permissionDecisionReason": reason}}, ensure_ascii=False))
        return 0
    except Exception as e:  # noqa: BLE001 - fail closed
        print(f"Dewdesk 守卫出错，已阻止这次操作：{e}", file=sys.stderr)
        return 2


def cmd_request_confirmation(a) -> int:
    p = Paths(Path(a.state_dir))
    entry = queue_confirmation(p, a.task, a.command, a.reason or "")
    if entry is None:
        print(json.dumps({"result": "unknown_task"}))
        return 1
    print(json.dumps({"result": "queued", "id": entry["id"],
                      "next": "Continue with other parts; end with STATUS: needs_confirmation."}, ensure_ascii=False))
    return 0


# ----------------------------------------------------------------------------- visitors (门外待办)

def set_visitor(p: Paths, cfg: dict, task: dict, text: str | None) -> None:
    """Show (text) or clear (None) the task's visitor note in Dewdesk. Only
    notes whose id starts with `auto-` are ever written or removed."""
    if not cfg.get("visitors", True) and text is not None:
        return
    nid = NOTE_PREFIX + re.sub(r"[^A-Za-z0-9_.:-]", "-", task["id"])
    try:
        with file_lock(p.notes_lock):
            try:
                notes = json.loads(p.notes.read_bytes())
            except FileNotFoundError:
                notes = []
            if not isinstance(notes, list):
                return
            existing = next((n for n in notes if n.get("id") == nid), None)
            if text is None:
                if existing is None:
                    return
                notes = [n for n in notes if n.get("id") != nid]
            elif existing is not None:
                if existing.get("text") == text:
                    return
                existing["text"] = text
            else:
                used = {n.get("slot") for n in notes}
                slot = 0
                while slot in used:
                    slot += 1
                notes.append({"id": nid, "text": text[:2000], "createdAt": now() - APPLE_EPOCH, "slot": slot,
                              "priority": 2})
            atomic_write(p.notes, json.dumps(notes, ensure_ascii=False).encode())
    except Exception:
        pass


def visitor_text(task: dict) -> str | None:
    pending = [c for c in task["confirmations"] if c["state"] == "pending"]
    if task["status"] == "needs_confirmation":
        what = pending[0]["command"][:80] if pending and pending[0]["command"] else (task.get("last_summary") or "")
        return f"自主工作 · 待你确认：{task['title']}\n{what}".strip()
    if task["status"] == "review":
        return f"自主工作 · 做完了，待验收：{task['title']}\n{task.get('last_summary') or ''}".strip()
    if task["status"] in ("blocked", "failed"):
        return f"自主工作 · {STATUS_LABELS[task['status']]}：{task['title']}\n{task.get('last_summary') or ''}".strip()
    return None


# ----------------------------------------------------------------------------- one round

RULES = """你是 Dewdesk 的「自主工作」助手，主人不在场。你在一份隔离的 git worktree 副本里推进看板上的一个任务。

铁律（有钩子强制执行，违反会被直接拦下）：
1. 只改副本目录 {worktree} 里的文件（临时目录除外）。不要碰原仓库 {repo}，也不要碰任何别的目录。
2. 不做任何会影响线上、生产、共享环境或他人的事：不 push、不开/合 PR、不部署、不发布包、不连远端机器、不写远端 API 或数据库、不改线上配置、不发消息或邮件。
3. 如果任务确实需要这类操作，不要尝试绕过。运行：
   {py} {script} request-confirmation --state-dir '{state}' --task {task} --command '<要执行的确切命令>' --reason '<为什么需要>'
   这条命令要单独运行（不加管道、重定向或别的命令）。然后继续做不依赖它的部分，最后写 STATUS: needs_confirmation。被钩子拦下的命令也会自动排队。
4. 把进展提交到当前分支 {branch}（只在本地，git add/commit），提交信息写清楚。不要切到别的分支、不要合并到 main。
5. 改完要验证：跑相关的构建和测试，如实说明结果。不确定的事情不要编。

每一轮结束时，最后一条消息就是给主人的汇报（中文、简洁），包括：
- 这一轮做了什么（提到关键文件）
- 怎么验证的、结果如何
- 风险、没做完的、需要主人决定的
- 下一步打算
最后一行必须是以下之一：
STATUS: done   —— 你认为已经可以交给主人验收合并了
STATUS: continue —— 还有工作，下一轮接着做（先把进度提交）
STATUS: needs_confirmation —— 需要主人确认才能继续
STATUS: blocked —— 缺信息或做不下去，写清楚缺什么"""

STATUS_LINE = re.compile(r"STATUS:\s*(done|continue|needs_confirmation|blocked)\b", re.I)


def ensure_worktree(p: Paths, task: dict) -> None:
    if task.get("worktree") and Path(task["worktree"]).exists():
        return
    repo = task["repo"]
    base = git(repo, "rev-parse", "--verify", task.get("base_ref") or "HEAD")
    if base.returncode != 0:
        raise RuntimeError(f"找不到基准 {task.get('base_ref')}: {base.stderr.strip()[:200]}")
    commit = base.stdout.strip()
    branch = f"dewdesk-auto/{task['id']}"
    path = p.worktrees / task["id"]
    p.worktrees.mkdir(parents=True, exist_ok=True)
    exists = git(repo, "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}").returncode == 0
    args = ["worktree", "add", str(path), branch] if exists else ["worktree", "add", "-b", branch, str(path), commit]
    r = git(repo, *args, timeout=300)
    if r.returncode != 0:
        raise RuntimeError(f"创建副本失败：{(r.stderr or r.stdout).strip()[:300]}")
    task.update(worktree=str(path.resolve()), branch=branch, base_commit=task.get("base_commit") or commit)


def guard_settings(p: Paths, task: dict) -> str:
    py = sys.executable or "/usr/bin/python3"
    hook = (f"{shlex.quote(py)} {shlex.quote(str(SCRIPT))} guard --state-dir {shlex.quote(str(p.root))} "
            f"--task {shlex.quote(task['id'])} --worktree {shlex.quote(task['worktree'])}")
    return json.dumps({"hooks": {"PreToolUse": [{"matcher": "*", "hooks": [
        {"type": "command", "command": hook, "timeout": 20}]}]}})


def round_prompt(task: dict) -> str:
    if not task.get("session_id"):
        return (f"任务：{task['title']}\n\n说明：\n{task['detail'] or '（无补充说明）'}\n\n"
                f"副本目录：{task['worktree']}\n分支：{task['branch']}（基于 {task['base_commit'][:10]}）\n"
                "先读懂相关代码，再动手。按铁律工作，最后按要求写汇报和 STATUS。")
    lines = ["继续推进这个任务。"]
    decided = [c for c in task["confirmations"] if c["state"] in ("approved", "denied") and not c.get("told")]
    for c in decided:
        verdict = "主人已批准，可以执行这条确切命令" if c["state"] == "approved" else "主人拒绝了，不要执行，换别的方式或在汇报里说明"
        lines.append(f"- {verdict}：{c['command'] or c['reason']}")
    for note in task.get("owner_notes", []):
        if not note.get("told"):
            lines.append(f"- 主人补充：{note['text']}")
    lines.append("按铁律工作，最后按要求写汇报和 STATUS。")
    return "\n".join(lines)


def build_command(p: Paths, cfg: dict, task: dict) -> list[str]:
    rules = RULES.format(worktree=task["worktree"], repo=task["repo"], py=sys.executable or "python3",
                         script=SCRIPT, state=p.root, task=task["id"], branch=task["branch"])
    cmd = [claude_binary(cfg), "-p", "--output-format", "stream-json", "--verbose",
           "--permission-mode", "dontAsk",
           "--allowedTools", "Read", "Edit", "Write", "MultiEdit", "NotebookEdit", "Glob", "Grep", "Bash",
           "WebFetch", "WebSearch", "Task", "Agent", "TodoWrite",
           "--settings", guard_settings(p, task),
           "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
           "--disable-slash-commands",
           "--append-system-prompt", rules]
    if cfg.get("model"):
        cmd += ["--model", str(cfg["model"])]
    if task.get("session_id"):
        cmd += ["--resume", task["session_id"]]
    return cmd


def git_summary(task: dict) -> str:
    wt, base = task["worktree"], task["base_commit"]
    out = []
    log = git(wt, "log", "--oneline", "--no-decorate", f"{base}..HEAD")
    commits = [line for line in log.stdout.splitlines() if line.strip()]
    out.append(f"- 提交（相对基准）：{len(commits)} 个")
    out += [f"  - `{c[:100]}`" for c in commits[:15]]
    stat = git(wt, "diff", "--shortstat", f"{base}")
    if stat.stdout.strip():
        out.append(f"- 改动：{stat.stdout.strip()}")
    dirty = git(wt, "status", "--porcelain")
    n = len([x for x in dirty.stdout.splitlines() if x.strip()])
    if n:
        out.append(f"- 还有 {n} 个文件未提交")
    return "\n".join(out)


def append_report(p: Paths, task: dict, outcome: str, result_text: str, cost: float | None,
                  usage: dict | None) -> Path:
    p.reports.mkdir(parents=True, exist_ok=True)
    path = p.reports / f"{task['id']}.md"
    if not path.exists():
        header = (f"# {task['title']}\n\n- 任务：`{task['id']}`\n- 原仓库：`{task['repo']}`\n"
                  f"- 副本：`{task['worktree']}`\n- 分支：`{task['branch']}`（本地，未推送）\n"
                  f"- 基准：`{task['base_commit']}`\n\n{task['detail']}\n")
        atomic_write(path, header.encode())
    remaining = remaining_percent(usage)
    lines = [f"\n---\n\n## 第 {task['rounds']} 轮 · {dt.datetime.now():%Y-%m-%d %H:%M} · {outcome}\n"]
    meta = []
    if cost is not None:
        meta.append(f"本轮约 ${cost:.2f}（按 API 价格计）")
    if remaining is not None:
        meta.append(f"剩余用量约 {remaining}%")
    if meta:
        lines.append("- " + " · ".join(meta))
    try:
        lines.append(git_summary(task))
    except Exception as e:  # noqa: BLE001
        lines.append(f"- 读取 git 状态失败：{e}")
    pending = [c for c in task["confirmations"] if c["state"] == "pending"]
    if pending:
        lines.append("- 待你确认：")
        lines += [f"  - `{c['command'][:300]}` —— {c['reason']}" for c in pending]
    lines.append("\n### Agent 汇报\n")
    lines.append(result_text.strip() or "（没有汇报内容）")
    with open(path, "a", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return path


def first_line(text: str) -> str:
    for line in text.splitlines():
        line = line.strip().lstrip("#-* ").strip()
        if line and not STATUS_LINE.match(line):
            return line[:120]
    return ""


class Stop(Exception):
    pass


def run_round(p: Paths, cfg: dict, task_id: str, should_stop) -> str:
    """Runs one Claude session round for a task. Returns the task's new status."""
    with board(p) as tasks:
        task = next((t for t in tasks if t["id"] == task_id), None)
        if task is None or task["status"] not in RUNNABLE:
            raise RuntimeError("任务已被移除或暂停")
        ensure_worktree(p, task)
        task["status"] = "running"
        task["rounds"] += 1
        task["updated_at"] = iso()
        snapshot = json.loads(json.dumps(task))
    set_visitor(p, cfg, snapshot, None)
    cmd = build_command(p, cfg, snapshot)
    prompt = round_prompt(snapshot)
    p.logs.mkdir(parents=True, exist_ok=True)
    log_path = p.logs / f"{task_id}-r{snapshot['rounds']}.jsonl"
    env = dict(os.environ, PATH=login_path(), DEWDESK_AUTOPILOT="1", DEWDESK_AUTOPILOT_TASK=task_id)
    env.pop("CLAUDECODE", None)
    proc = subprocess.Popen(cmd, cwd=snapshot["worktree"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, env=env, start_new_session=True)
    proc.stdin.write(prompt)
    proc.stdin.close()
    lines: queue.Queue = queue.Queue()

    def pump():
        for line in proc.stdout:
            lines.put(line)
        lines.put(None)

    threading.Thread(target=pump, daemon=True).start()
    deadline = now() + 60 * float(cfg.get("round_timeout_minutes") or 60)
    result, session_id, usage, stop_reason = None, snapshot.get("session_id"), None, None
    written = 0
    with open(log_path, "w", encoding="utf-8") as log:
        while True:
            try:
                line = lines.get(timeout=2)
            except queue.Empty:
                line = ""
            if line is None:
                break
            if line:
                if written < 20 * 1024 * 1024:
                    log.write(line)
                    written += len(line)
                try:
                    event = json.loads(line)
                except ValueError:
                    event = {}
                if event.get("type") == "system" and event.get("subtype") == "init" and event.get("session_id"):
                    session_id = event["session_id"]
                    with board(p) as tasks:
                        for t in tasks:
                            if t["id"] == task_id:
                                t["session_id"] = session_id
                got = usage_from_event(event)
                if got:
                    usage = got
                    record_usage(p, got, "run")
                if event.get("type") == "result":
                    result = event
            if stop_reason is None:
                if now() > deadline:
                    stop_reason = "本轮超时"
                else:
                    stop_reason = should_stop(usage)
                if stop_reason:
                    try:
                        os.killpg(proc.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    threading.Timer(10, lambda: _kill(proc)).start()
    proc.wait()
    proc.stdout.close()
    text = (result or {}).get("result") or ""
    cost = (result or {}).get("total_cost_usd")
    match = None
    for match in STATUS_LINE.finditer(text):
        pass
    declared = match.group(1).lower() if match else None
    with board(p) as tasks:
        task = next((t for t in tasks if t["id"] == task_id), None)
        if task is None:          # removed by the owner while it ran
            return "removed"
        task["session_id"] = (result or {}).get("session_id") or session_id
        task["cost_usd"] = round(float(task.get("cost_usd") or 0) + float(cost or 0), 4)
        if result is not None:    # the agent has seen this round's decisions and notes
            for c in task["confirmations"]:
                if c["state"] in ("approved", "denied"):
                    c["told"] = True
            for n in task.get("owner_notes", []):
                n["told"] = True
        pending = any(c["state"] == "pending" for c in task["confirmations"])
        if stop_reason:
            # The owner's pause wins over "carry on next time".
            status = "paused" if task["status"] == "paused" else "working"
            outcome = f"中途停下（{stop_reason}）" + ("" if status == "paused" else "，下次接着做")
            task["rounds"] = max(0, task["rounds"] - 1) if not text else task["rounds"]
        elif result is None or result.get("is_error"):
            task["failures"] = int(task.get("failures") or 0) + 1
            status = "failed" if task["failures"] >= 2 else "working"
            outcome = "运行出错" + ("，已停止" if status == "failed" else "，稍后重试")
            if not text:
                text = f"运行没有正常结束（退出码 {proc.returncode}）。日志：{log_path}"
        else:
            task["failures"] = 0
            if pending or declared == "needs_confirmation":
                status, outcome = "needs_confirmation", "需要你确认"
                if not pending:
                    task["confirmations"].append({"id": uuid.uuid4().hex[:8], "command": "",
                                                  "reason": first_line(text) or "Agent 需要你确认后再继续",
                                                  "tool": "note", "state": "pending", "requested_at": iso(),
                                                  "decided_at": None})
            elif declared == "done":
                status, outcome = "review", "完成，待验收"
            elif declared == "blocked":
                status, outcome = "blocked", "卡住了"
            elif task["rounds"] >= cfg["max_rounds"]:
                status, outcome = "review", f"已到 {cfg['max_rounds']} 轮上限，先交给你看"
            else:
                status, outcome = "working", "继续推进"
        if task["status"] == "paused":
            status = "paused"
        task["status"] = status
        task["last_result"] = outcome
        summary = first_line(text)
        if summary:
            task["last_summary"] = summary
        task["updated_at"] = iso()
        report = append_report(p, task, outcome, text, cost, usage)
        task["report"] = str(report)
        final = json.loads(json.dumps(task))
    set_visitor(p, cfg, final, visitor_text(final))
    return final["status"]


def _kill(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


# ----------------------------------------------------------------------------- scheduling

def next_task(tasks: list[dict]) -> dict | None:
    runnable = [t for t in tasks if t["status"] in RUNNABLE]
    runnable.sort(key=lambda t: (-int(t.get("priority") or 1), 0 if t["status"] == "working" else 1, t["created_at"]))
    return runnable[0] if runnable else None


def write_status(p: Paths, state: str, message: str, cfg: dict, usage: dict | None, current: str | None = None):
    write_json(p.status, {
        "heartbeat": now(), "pid": os.getpid(), "state": state, "message": message,
        "current_task": current, "remaining_percent": remaining_percent(usage),
        "threshold": cfg["min_remaining_percent"], "enabled": cfg["enabled"],
    })


def tick(p: Paths, parent_alive=lambda: True) -> str:
    """One scheduling pass: returns the runner state it ended in."""
    cfg = load_config(p)
    usage = read_json(p.usage, None)
    if not cfg["enabled"]:
        write_status(p, "off", "自主工作已关闭", cfg, usage)
        return "off"
    with file_lock(p.lock):
        task = next_task(load_tasks(p))
    if task is None:
        write_status(p, "idle", "看板上没有可推进的任务", cfg, usage)
        return "idle"
    remaining = remaining_percent(usage)
    if remaining is None or (now() - usage.get("observed_at", 0)) > 60 * cfg["probe_interval_minutes"]:
        write_status(p, "probing", "正在读取剩余用量…", cfg, usage)
        usage = probe_usage(p, cfg) or usage
        remaining = remaining_percent(usage)
    if remaining is None:
        write_status(p, "usage_unknown", "读不到剩余用量，先不开工（需要 Claude 订阅登录）", cfg, usage)
        return "usage_unknown"
    if remaining < cfg["min_remaining_percent"]:
        write_status(p, "waiting_usage", f"剩余用量 {remaining}% 低于 {cfg['min_remaining_percent']}%，等用量恢复", cfg, usage)
        return "waiting_usage"
    write_status(p, "running", f"正在推进：{task['title']}", cfg, usage, task["id"])

    def should_stop(latest):
        if not parent_alive():
            return "Dewdesk 已退出"
        c = load_config(p)
        if not c["enabled"]:
            return "自主工作被关闭"
        with file_lock(p.lock):
            t = next((x for x in load_tasks(p) if x["id"] == task["id"]), None)
        if t is None or t["status"] != "running":
            return "任务被暂停或移除"
        r = remaining_percent(latest) if latest else None
        if r is not None and r < c["min_remaining_percent"]:
            return f"剩余用量降到 {r}%"
        write_status(p, "running", f"正在推进：{task['title']}", c, latest or usage, task["id"])
        return None

    try:
        status = run_round(p, cfg, task["id"], should_stop)
    except Exception as e:  # noqa: BLE001
        with board(p) as tasks:
            t = next((x for x in tasks if x["id"] == task["id"]), None)
            if t is not None and t["status"] in RUNNABLE + ("running",):
                t["status"] = "failed"
                t["last_result"] = "启动失败"
                t["last_summary"] = clean(str(e), 200)
                t["updated_at"] = iso()
        write_status(p, "error", f"{task['title']}：{clean(str(e), 120)}", cfg, usage)
        return "error"
    return f"ran:{status}"


def recover(p: Paths) -> None:
    """A task left `running` by a crashed or killed runner goes back to working."""
    with board(p) as tasks:
        for t in tasks:
            if t["status"] == "running":
                t["status"] = "working"
                t["last_result"] = "上次运行被中断，接着做"


def cmd_run(a) -> int:
    p = Paths(Path(a.state_dir))
    p.root.mkdir(parents=True, exist_ok=True)
    with open(p.runner_lock, "a+") as fh:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("another runner is active", file=sys.stderr)
            return 0
        parent = a.parent_pid

        stopping = threading.Event()

        def parent_alive() -> bool:
            if stopping.is_set():
                return False
            if not parent:
                return True
            try:
                os.kill(parent, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return True

        # Stop the running round (and its claude process group) before leaving.
        signal.signal(signal.SIGTERM, lambda *_: stopping.set())
        signal.signal(signal.SIGINT, lambda *_: stopping.set())
        recover(p)
        while parent_alive():
            state = tick(p, parent_alive)
            if state == "off":
                return 0
            if state.startswith("ran:"):
                time.sleep(3)
                continue
            # Idle states poll the config and board often, but usage rarely.
            for _ in range(30 if state in ("idle", "probing") else 60):
                if not parent_alive():
                    break
                time.sleep(2)
                if not load_config(p)["enabled"]:
                    write_status(p, "off", "自主工作已关闭", load_config(p), read_json(p.usage, None))
                    return 0
                if state == "idle":
                    with file_lock(p.lock):
                        if next_task(load_tasks(p)):
                            break
    return 0


# ----------------------------------------------------------------------------- CLI

def cmd_tick(a) -> int:
    print(tick(Paths(Path(a.state_dir))))
    return 0


def cmd_add(a) -> int:
    p = Paths(Path(a.state_dir))
    detail = a.detail
    if a.detail_file:
        detail = Path(a.detail_file).read_text()
    task = new_task(a.title, detail or "", a.repo, a.base, {"high": 2, "low": 0}.get(a.priority, 1))
    with board(p) as tasks:
        tasks.append(task)
    print(json.dumps({"result": "added", "id": task["id"]}, ensure_ascii=False))
    return 0


def cmd_list(a) -> int:
    p = Paths(Path(a.state_dir))
    with file_lock(p.lock):
        tasks = load_tasks(p)
    print(json.dumps({"tasks": tasks, "config": load_config(p), "usage": read_json(p.usage, None),
                      "remaining_percent": remaining_percent(read_json(p.usage, None))}, ensure_ascii=False, indent=1))
    return 0


def cmd_update(a) -> int:
    p = Paths(Path(a.state_dir))
    cfg = load_config(p)
    removed = None
    with board(p) as tasks:
        task = find(tasks, a.task)
        if a.action == "pause":
            if task["status"] in ("accepted",):
                raise SystemExit("task already accepted")
            task["status"] = "paused"
        elif a.action in ("resume", "retry"):
            task["status"] = "working" if task.get("session_id") else "queued"
            task["failures"] = 0
            if a.action == "retry" or task["rounds"] >= cfg["max_rounds"]:
                task["rounds"] = min(task["rounds"], max(0, cfg["max_rounds"] - 2))
        elif a.action == "note":
            if not a.text:
                raise SystemExit("--text required")
            task.setdefault("owner_notes", []).append({"text": clean(a.text, 2000), "at": iso()})
            if task["status"] in ("review", "blocked", "paused", "failed"):
                task["status"] = "working" if task.get("session_id") else "queued"
                task["rounds"] = min(task["rounds"], max(0, cfg["max_rounds"] - 2))
        elif a.action == "accept":
            task["status"] = "accepted"
        elif a.action == "remove":
            if task["status"] == "running":
                raise SystemExit("pause the task first")
            tasks.remove(task)
            removed = task
        task["updated_at"] = iso()
        snapshot = json.loads(json.dumps(task))
    set_visitor(p, cfg, snapshot, None if snapshot["status"] in ("accepted", "paused", "queued", "working") or removed
                else visitor_text(snapshot))
    if removed and a.drop_worktree and removed.get("worktree"):
        git(removed["repo"], "worktree", "remove", "--force", removed["worktree"], timeout=120)
    print(json.dumps({"result": a.action, "id": a.task, "status": snapshot["status"] if not removed else "removed"},
                     ensure_ascii=False))
    return 0


def decide(a, verdict: str) -> int:
    p = Paths(Path(a.state_dir))
    with board(p) as tasks:
        task = find(tasks, a.task)
        entry = next((c for c in task["confirmations"] if c["id"] == a.confirmation), None)
        if entry is None:
            raise SystemExit("no such confirmation")
        entry["state"] = verdict
        entry["decided_at"] = iso()
        entry.pop("told", None)
        if task["status"] == "needs_confirmation" and not any(c["state"] == "pending" for c in task["confirmations"]):
            task["status"] = "working" if task.get("session_id") else "queued"
        task["updated_at"] = iso()
        snapshot = json.loads(json.dumps(task))
    set_visitor(p, load_config(p), snapshot, visitor_text(snapshot))
    print(json.dumps({"result": verdict, "task": a.task, "status": snapshot["status"]}, ensure_ascii=False))
    return 0


def cmd_usage(a) -> int:
    p = Paths(Path(a.state_dir))
    usage = probe_usage(p, load_config(p)) if a.probe else read_json(p.usage, None)
    print(json.dumps({"usage": usage, "remaining_percent": remaining_percent(usage)}, ensure_ascii=False, indent=1))
    return 0


def cmd_config(a) -> int:
    p = Paths(Path(a.state_dir))

    def change(raw):
        if a.enabled is not None:
            raw["enabled"] = a.enabled == "on"
        if a.threshold is not None:
            if a.threshold not in THRESHOLDS:
                raise SystemExit(f"threshold must be one of {THRESHOLDS}")
            raw["min_remaining_percent"] = a.threshold
        if a.max_rounds is not None:
            raw["max_rounds"] = a.max_rounds
        if a.model is not None:
            raw["model"] = a.model or None

    cfg = save_config(p, change) if any(v is not None for v in (a.enabled, a.threshold, a.max_rounds, a.model)) \
        else load_config(p)
    print(json.dumps(cfg, ensure_ascii=False, indent=1))
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--state-dir", default=os.environ.get("DEWDESK_AUTOPILOT_DIR", str(DEFAULT_STATE)))
    sub = ap.add_subparsers(dest="cmd", required=True)

    def add(name, fn, **kw):
        sp = sub.add_parser(name, **kw)
        sp.add_argument("--state-dir", default=argparse.SUPPRESS)
        sp.set_defaults(fn=fn)
        return sp

    r = add("run", cmd_run, help="scheduling loop")
    r.add_argument("--parent-pid", type=int, default=0)
    add("tick", cmd_tick, help="one scheduling pass")
    ad = add("add", cmd_add, help="add a task")
    ad.add_argument("--title", required=True)
    ad.add_argument("--repo", required=True)
    ad.add_argument("--detail", default="")
    ad.add_argument("--detail-file")
    ad.add_argument("--base")
    ad.add_argument("--priority", choices=["high", "normal", "low"], default="normal")
    add("list", cmd_list, help="print the board")
    up = add("update", cmd_update, help="change a task")
    up.add_argument("task")
    up.add_argument("action", choices=["pause", "resume", "retry", "accept", "remove", "note"])
    up.add_argument("--text")
    up.add_argument("--drop-worktree", action="store_true")
    for name, verdict in (("approve", "approved"), ("deny", "denied")):
        d = add(name, lambda a, v=verdict: decide(a, v), help=f"{name} a queued confirmation")
        d.add_argument("task")
        d.add_argument("confirmation")
    rc = add("request-confirmation", cmd_request_confirmation, help="(agent) ask the owner first")
    rc.add_argument("--task", required=True)
    rc.add_argument("--command", required=True)
    rc.add_argument("--reason", default="")
    us = add("usage", cmd_usage, help="usage reading")
    us.add_argument("--probe", action="store_true")
    cf = add("config", cmd_config, help="show or change config")
    cf.add_argument("--enabled", choices=["on", "off"])
    cf.add_argument("--threshold", type=int)
    cf.add_argument("--max-rounds", type=int)
    cf.add_argument("--model")
    g = add("guard", cmd_guard, help="PreToolUse hook (internal)")
    g.add_argument("--task", required=True)
    g.add_argument("--worktree", required=True)
    a = ap.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
