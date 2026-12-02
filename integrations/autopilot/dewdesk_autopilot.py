#!/usr/bin/env python3
"""Dewdesk 自主工作（autopilot）: a task board that headless Claude Code works
through on its own while the owner's remaining usage stays above a threshold.

Safety model, in order of strength:
  1. Every task runs in its own git worktree under the state directory, on a
     local branch `dewdesk-auto/<id>`. The owner's checkout is never touched.
     A task whose folder holds several repositories first gets a read-only
     pass that only decides which of them it belongs to.
  2. A PreToolUse hook (`guard`) is installed for every run. It denies file
     edits outside the worktree, any MCP tool, and any shell command that could
     reach something shared or in production (push, deploy, publish, remote
     shells, sending messages, writes to remote APIs or databases, ...). Those
     commands are queued as confirmations; the owner approves or denies them in
     the app, and only an exact approved command is let through afterwards.
  3. Runs use `--permission-mode dontAsk` with an explicit tool list, no MCP
     servers and no skills/slash commands.
  4. The agent is told all of the above and asked to stop and ask instead.

The Dewdesk app writes config.json (enabled, min_remaining_percent, auto_intake) and starts
`run` while the feature is on; `run` exits on its own when it is turned off or
the app goes away. Everything else here is plumbing the app and tests call.

  run       scheduling loop (started by the app)
  tick      one scheduling pass, then exit
  add       put a task on the board
  intake    take the owner's open to-dos (a JSON list on stdin) onto the board,
            a couple at a time; a to-do is only ever taken once
  list      print the board as JSON
  update    pause / resume / accept / retry / remove a task, add a note, or
            link it to a project and the session that coordinates it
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
    # Take the owner's open to-dos onto the board without being asked.
    "auto_intake": True,
}
THRESHOLDS = [10, 20, 30, 40, 50, 60, 70, 80, 90]
RUNNABLE = ("queued", "working")
# A confirmation the owner has dealt with. `answered` is a question (no
# command) the owner replied to in words instead of approving or denying.
DECIDED = ("approved", "denied", "answered")
STATUS_LABELS = {
    "queued": "排队中", "working": "推进中", "running": "正在做", "needs_confirmation": "待你确认",
    "review": "待验收", "blocked": "卡住了", "failed": "失败", "paused": "已暂停", "accepted": "已验收",
}
USAGE_MAX_AGE = 30 * 60
MAX_TEXT = 4000
NOTE_PREFIX = "auto-"
# To-dos held at once that Claude has not finished with: one in hand, one on
# deck. The rest stay in the owner's list until there is room.
INTAKE_AHEAD = 2
INTAKE_KEEP = 2000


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
        self.intake = root / "intake.json"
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


SKIP_DIRS = {"node_modules", "Library", "__pycache__", "Pods", "DerivedData", "venv"}


def discover_checkouts(folder: str, depth: int = 3, limit: int = 400) -> list[str]:
    """Git checkouts below a folder that is not one itself. A directory with a
    `.git` entry is one and is not searched further; hidden folders are
    skipped, except `.worktrees`."""
    found: list[str] = []

    def walk(path: str, left: int) -> None:
        try:
            entries = sorted(os.scandir(path), key=lambda e: e.name)
        except OSError:
            return
        for entry in entries:
            if len(found) >= limit:
                return
            try:
                if not entry.is_dir(follow_symlinks=False):
                    continue
            except OSError:
                continue
            if entry.name in SKIP_DIRS or (entry.name.startswith(".") and entry.name != ".worktrees"):
                continue
            if os.path.lexists(os.path.join(entry.path, ".git")):
                found.append(entry.path)
            elif left > 1:
                walk(entry.path, left - 1)

    walk(folder, depth)
    return found


def resolve_place(path: str) -> tuple[str | None, str | None]:
    """Where a task is worked on → (repository, workspace). A folder inside a
    repository is that repository, and a folder holding exactly one names it.
    A folder holding several is a workspace: which repository the task belongs
    to is decided, read-only, when the task starts."""
    folder = Path(path.strip()).expanduser() if path and path.strip() else None
    if folder is None or not folder.is_absolute() or not folder.is_dir():
        raise SystemExit(f"not a folder: {path}")
    inside = git(folder, "rev-parse", "--show-toplevel")
    if inside.returncode == 0:
        return str(Path(inside.stdout.strip()).resolve()), None
    folder = folder.resolve()
    if folder in (Path("/"), Path.home().resolve()):
        raise SystemExit(f"too broad to look for a repository in: {path}")
    found = discover_checkouts(str(folder))
    if not found:
        raise SystemExit(f"no git repository in {path}")
    if len(found) == 1:
        return repo_root(found[0]), None
    return None, str(folder)


def workspace_repositories(workspace: str) -> list[dict]:
    """The repositories a workspace holds, the worktrees of one repository
    merged: [{name, main, default, checkouts}], main being its main checkout
    and default the branch new work usually starts from."""
    groups: dict[str, list[str]] = {}
    for path in discover_checkouts(workspace):
        common = git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")
        if common.returncode == 0 and common.stdout.strip():
            groups.setdefault(os.path.realpath(common.stdout.strip()), []).append(os.path.realpath(path))
    out = []
    for checkouts in groups.values():
        listing = git(checkouts[0], "worktree", "list", "--porcelain")
        main = next((line[9:] for line in listing.stdout.splitlines() if line.startswith("worktree ")), "")
        if not main or not Path(main).is_dir() or git(main, "rev-parse", "--show-toplevel").returncode != 0:
            main = checkouts[0]    # a bare or missing main checkout: any of its worktrees will do
        remote = git(main, "config", "--get", "remote.origin.url").stdout.strip().rstrip("/")
        name = re.sub(r"\.git$", "", re.split(r"[/:]", remote)[-1]) if remote else ""
        default = git(main, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD").stdout.strip()
        if not default:
            default = next((ref for ref in ("origin/master", "origin/main")
                            if git(main, "rev-parse", "--verify", "--quiet", ref).returncode == 0), "HEAD")
        out.append({"name": name or Path(main).name, "main": os.path.realpath(main), "default": default,
                    "checkouts": sorted(checkouts)})
    out.sort(key=lambda r: (r["name"].lower(), r["main"]))
    return out


def link_id(value: str | None, what: str) -> str | None:
    """An opaque id from the app (a project group, a coordinating session), or
    None. It is stored and shown, never interpreted or executed here."""
    value = (value or "").strip()
    if not value:
        return None
    if len(value) > 200 or any(ord(ch) < 32 or ord(ch) == 127 for ch in value):
        raise SystemExit(f"bad {what}")
    return value


def load_intake(p: Paths) -> dict:
    """note id → {task, title, state, at, reason?}: every to-do ever taken.
    Read and written under the board lock."""
    raw = read_json(p.intake, {})
    notes = raw.get("notes") if isinstance(raw, dict) else None
    return notes if isinstance(notes, dict) else {}


def save_intake(p: Paths, notes: dict) -> None:
    if len(notes) > INTAKE_KEEP:
        newest = sorted(notes, key=lambda k: str(notes[k].get("at") or ""))[-INTAKE_KEEP:]
        notes = {k: notes[k] for k in newest}
    write_json(p.intake, {"notes": notes, "version": 1})


def mark_intake(p: Paths, task: dict, state: str, reason: str | None = None) -> None:
    """Records what became of a to-do's task. Call with the board locked."""
    note = task.get("source_note")
    if not note:
        return
    ledger = load_intake(p)
    entry = ledger.setdefault(note, {"task": task["id"], "title": task["title"]})
    entry.update(state=state, at=iso())
    if reason is not None:
        entry["reason"] = clean(reason, 400)
    if task.get("report"):
        entry["report"] = task["report"]
    save_intake(p, ledger)


def new_task(title: str, detail: str, repo: str, base: str | None, priority: int = 1,
             project: str | None = None, parent_session: str | None = None, source_note: str | None = None) -> dict:
    tid = dt.datetime.now().strftime("%m%d-") + uuid.uuid4().hex[:6]
    root, workspace = resolve_place(repo)
    return {
        # The owner's to-do this task was taken from, when nobody typed it in.
        "source_note": link_id(source_note, "note"),
        # Set instead of `repo` while the repository is still to be chosen.
        "workspace": workspace,
        # Which project the task belongs to and which session coordinates it.
        # Both are optional labels for the app's project view.
        "project": link_id(project, "project"), "parent_session": link_id(parent_session, "parent session"),
        "id": tid, "title": clean(title, 120), "detail": clean(detail), "repo": root,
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
    (r"\bdocker\s+(push|login)\b|\bdocker\s+(compose\s+)?.*\s--context\b", "推送镜像或操作远端 Docker"),
    (r"\b(npm|yarn|pnpm|bun)\s+(publish|unpublish|deprecate|dist-tag|owner|access|login)\b", "发布包"),
    (r"\b(cargo\s+publish|twine\s+upload|gem\s+push|pod\s+trunk|poetry\s+publish|flit\s+publish|fastlane)\b"
     r"|\bxcrun\s+(altool|notarytool)\b", "发布包或提交应用"),
    (r"\bdefaults\s+(write|delete)\b", "修改系统偏好"),
    (r"\bclaude\b\s+(mcp|config|plugin|update)\b", "修改 Claude 配置"),
]
# Programs that reach other machines or change this one. Their names are also
# ordinary words and directory names (`clients/tcc`, `docs/security`), so
# unlike the phrases above a name only counts where it would be run.
GUARDED_TOOLS: list[tuple[frozenset[str], str]] = [
    (frozenset("kubectl helm terraform pulumi ansible ansible-playbook serverless sls vercel netlify flyctl heroku"
               " firebase cdk eksctl aws gcloud az doctl wrangler".split()), "云平台或部署工具"),
    (frozenset("ssh scp sftp rsync mosh telnet ftp".split()), "连接远端机器"),
    (frozenset("mysql psql mongo mongosh redis-cli sqlcmd clickhouse-client cqlsh".split()), "操作数据库"),
    (frozenset("lark-cli bytedcli gdpa-cli bits tce tcc bytefaas faas doas merlin hdfs oncall-cli argos".split()),
     "公司内部平台或消息工具"),
    (frozenset("sudo launchctl pmset osascript security systemsetup networksetup csrutil spctl".split()), "系统级操作"),
    (frozenset(["crontab"]), "修改定时任务"),
]
GUARDED_NAMES = frozenset().union(*(names for names, _ in GUARDED_TOOLS))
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
                           r"|\$\(|`|[<>]\(")
SHELL_PUNCT = set(";&|<>()`$")


DATA_COMMANDS = {"grep", "egrep", "fgrep", "rg", "ag", "echo", "printf", "cat", "git", "sed", "awk", "find", "ls",
                 "head", "tail", "wc", "sort", "uniq", "cut", "tr", "jq", "test", "[", "cd", "true", "mkdir", "touch",
                 "gofmt", "diff", "cmp", "stat", "file", "du", "nl", "basename", "dirname", "realpath", "pwd", "which"}
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=\S*")
QUOTED = re.compile(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)(\w+)\1.*?\n(.*?\n)?\s*\2\s*$", re.S | re.M)
# The few ways a data command starts another program.
GIT_RUNS = {"bisect", "foreach", "filter-branch", "difftool", "mergetool", "-c", "-x", "--config-env"}
FIND_RUNS = {"-exec", "-execdir", "-ok", "-okdir"}


def _data_only(command: str) -> bool:
    """True when every command in a pipeline/list starts with a bare, known
    command whose quoted arguments are data (messages, patterns, text)."""
    for segment in re.split(r"&&|\|\||[;|\n]", _strip_quoted_raw(command)):
        words = segment.strip().split()
        while words and ASSIGNMENT.fullmatch(words[0]):
            words.pop(0)
        if words and words[0] not in DATA_COMMANDS:
            return False
    return True


def _strip_quoted(command: str) -> str:
    return _strip_quoted_raw(command) if _data_only(command) else command


def _strip_quoted_raw(command: str) -> str:
    """Drop heredoc bodies and the contents of quoted strings: commit
    messages, grep patterns and echo text are data, not commands."""
    return QUOTED.sub("''", HEREDOC.sub("<<HEREDOC", command))


def _arguments_are_data(words: list[str]) -> bool:
    """cat, grep, cd, gofmt… read their arguments; they do not run them."""
    if words[0] not in DATA_COMMANDS:
        return False
    if words[0] == "git":
        return not any(w in GIT_RUNS or w.startswith("--exec") for w in words[1:])
    if words[0] == "find":
        return not any(w in FIND_RUNS for w in words[1:])
    return True


def _tools_run(command: str, cwd: str) -> set[str]:
    """The guarded programs this command line would start. A name counts as
    the command of a step, or anywhere in a step whose command may run its
    arguments (env, time, npx, make…). What cat, grep or gofmt are handed is
    a file or a pattern: `cat clients/tcc/a.go` starts no tcc."""
    def named(text: str) -> set[str]:
        out = set()
        for word in re.split(r"[\s\"'`=;|&(){}<>,]+", text):
            name = word.rsplit("/", 1)[-1]
            if name not in GUARDED_NAMES:
                continue
            if "/" in word:
                path = os.path.expandvars(word)
                # A directory or a source path that shares the name is not the program.
                if not re.search(r"[$*?\[]", path) and not os.path.isfile(_resolve(path, cwd)):
                    continue
            out.add(name)
        return out

    if HEREDOC.search(command) and not _data_only(command):
        return named(command)
    body = HEREDOC.sub("<<HEREDOC", command)
    masked = QUOTED.sub(lambda m: "\0" * len(m.group()), body)
    breaks = [m.span() for m in re.finditer(r"&&|\|\||[;|&\n]", masked)] + [(len(masked), len(masked))]
    found: set[str] = set()
    start = 0
    for end, resume in breaks:
        spans = [(start + m.start(), start + m.end()) for m in re.finditer(r"\S+", masked[start:end])]
        while spans and ASSIGNMENT.fullmatch(masked[spans[0][0]:spans[0][1]]):
            spans.pop(0)
        if spans:
            head = body[spans[0][0]:spans[0][1]].strip("\"'").rsplit("/", 1)[-1]
            if head in GUARDED_NAMES:
                found.add(head)
            if not _arguments_are_data([masked[a:b] for a, b in spans]):
                found |= named(body[start:end])
        start = resume
    return found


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
    wrapped = bool(EXEC_WRAPPERS.search(command))
    scan = command if wrapped else _strip_quoted(command)
    flat = " " + re.sub(r"\s+", " ", scan) + " "
    production = next((label for pattern, label in PRODUCTION_PATTERNS if re.search(pattern, flat)), None)
    if production is None:
        # Behind a wrapper any word of the line may end up being run.
        run = ({n for n in GUARDED_NAMES if re.search(rf"\b{re.escape(n)}\b", flat)} if wrapped
               else _tools_run(command, cwd))
        production = next((label for names, label in GUARDED_TOOLS if names & run), None)
    if production is not None:
        return ("deny", f"「{production}」可能影响线上或共享环境，已排队等主人确认。不要换别的方式绕过；"
                "先做其它部分，结束时写 STATUS: needs_confirmation。", (command, production))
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
        if a.scout:
            # Choosing a repository only ever reads.
            decision, reason, request = (("allow", "", None) if tool in SCOUT_TOOLS else
                                         ("deny", "选仓库这一步只能读（Read、Glob、Grep），不能运行命令或修改文件。", None))
        else:
            if not a.worktree or not task.get("repo"):
                raise RuntimeError("task has no copy yet")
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
        what = (pending[0]["command"] or pending[0]["reason"])[:80] if pending else (task.get("last_summary") or "")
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
STATUS: needs_confirmation —— 需要主人确认才能继续。如果不是在等某条命令被批准，而是有事要主人回答或拍板，在这一行的上一行写 `ASK: <一句话说清楚要主人决定什么，以及你建议怎么做>`
STATUS: blocked —— 缺信息或做不下去，写清楚缺什么"""

STATUS_LINE = re.compile(r"STATUS:\s*(done|continue|needs_confirmation|blocked|skip|ready)\b", re.I)
ASK_LINE = re.compile(r"^\s*ASK:\s*(.+?)\s*$", re.M)
REPO_LINE = re.compile(r"^\s*REPO:\s*(.+?)\s*$", re.M)
BASE_LINE = re.compile(r"^\s*BASE:\s*(\S+)\s*$", re.M)
SCOUT_TOOLS = ("Read", "Glob", "Grep", "TodoWrite")
SCOUT = """你是 Dewdesk 的「自主工作」助手，主人不在场。看板上有一个任务，但它所在的目录 {workspace} 不是一个 git 仓库，而是放着多个仓库的工作区。你现在只做一件事：判断这个任务该在哪个仓库里做。你只有只读工具（Read、Glob、Grep），别的工具会被拦下；不要尝试修改任何东西。

工作区里的仓库（同一个仓库的多个 worktree 已合并成一条）：
{repositories}

做法：先读工作区的说明（CLAUDE.md、AGENTS.md、README），必要时在候选仓库的主检出目录里搜关键词，确认相关代码在哪。然后给出结论，最后几行必须是下面三种之一。

1. 能靠改其中一个仓库的代码或文档推进。先用几句话写清楚为什么是这个仓库、相关代码大概在哪些文件（下一步动手时会看到这段话），然后：
REPO: <上面列表里的序号>
BASE: <从哪个分支或提交开始；通常就是列表里的默认分支，拿不准就不写这一行>
STATUS: ready

2. 本质上不是代码工作（回消息、开会、线上操作、要别人配合……），或者和这些仓库都无关。用一两句话说明原因，然后：
STATUS: skip

3. 是代码工作，但判断不了该在哪个仓库，或缺关键信息。写清楚缺什么，然后：
STATUS: blocked"""
TRIAGE = """

这条任务是从主人的待办里自动接手的，主人没有专门交代过范围。动手前先判断：这件事能不能靠在这个仓库的副本里改代码或文档来推进？
- 能：照常做。
- 不能（比如本质上是回消息、开会、线上操作、要别人配合，或者和这个仓库无关）：什么都不要改、不要提交，用一两句话说明原因，最后一行写 STATUS: skip。这条待办会原样退回给主人。
- 方向对但缺关键信息：写清楚缺什么，最后一行写 STATUS: blocked。"""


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


def owner_notes(task: dict) -> list[str]:
    return [f"- 主人补充：{note['text']}" for note in task.get("owner_notes", []) if not note.get("told")]


def scout_prompt(task: dict) -> str:
    return "\n".join([f"任务：{task['title']}\n\n说明：\n{task['detail'] or '（无补充说明）'}"] + owner_notes(task))


def scout_command(p: Paths, cfg: dict, task: dict, repositories: list[dict]) -> list[str]:
    listing = "\n".join(
        f"{index}. {repo['name']} —— 主检出 {repo['main']}，默认分支 {repo['default']}"
        + (f"，另有 {len(repo['checkouts']) - 1} 个 worktree" if len(repo["checkouts"]) > 1 else "")
        for index, repo in enumerate(repositories, 1))
    hook = (f"{shlex.quote(sys.executable or '/usr/bin/python3')} {shlex.quote(str(SCRIPT))} guard "
            f"--state-dir {shlex.quote(str(p.root))} --task {shlex.quote(task['id'])} --scout")
    settings = json.dumps({"hooks": {"PreToolUse": [{"matcher": "*", "hooks": [
        {"type": "command", "command": hook, "timeout": 20}]}]}})
    cmd = [claude_binary(cfg), "-p", "--output-format", "stream-json", "--verbose",
           "--permission-mode", "dontAsk", "--allowedTools", *SCOUT_TOOLS,
           "--settings", settings,
           "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
           "--disable-slash-commands",
           "--append-system-prompt", SCOUT.format(workspace=task["workspace"], repositories=listing)]
    if cfg.get("model"):
        cmd += ["--model", str(cfg["model"])]
    return cmd


def round_prompt(task: dict) -> str:
    if not task.get("session_id"):
        scouted = (f"\n\n选仓库时的判断（供参考，动手前自己再核对）：\n{task['scout']}" if task.get("scout") else "")
        return (f"任务：{task['title']}\n\n说明：\n{task['detail'] or '（无补充说明）'}\n\n"
                f"副本目录：{task['worktree']}\n分支：{task['branch']}（基于 {task['base_commit'][:10]}）\n"
                "先读懂相关代码，再动手。按铁律工作，最后按要求写汇报和 STATUS。"
                + scouted + (TRIAGE if task.get("source_note") and not task.get("scout") else ""))
    lines = ["继续推进这个任务。"]
    decided = [c for c in task["confirmations"] if c["state"] in DECIDED and not c.get("told")]
    for c in decided:
        if c["command"]:
            verdict = "主人已批准，可以执行这条确切命令" if c["state"] == "approved" else "主人拒绝了，不要执行，换别的方式或在汇报里说明"
            lines.append(f"- {verdict}：{c['command']}")
            continue
        # A question the agent asked, not a command: say what the owner answered.
        answer = {"approved": "主人同意，按你建议的做；没有另外的说明。",
                  "denied": "主人不同意。换别的做法；没有别的做法就在汇报里说明，以 STATUS: blocked 结束。",
                  }.get(c["state"], "主人的答复见下面的补充。")
        lines.append(f"- 你上一轮请主人决定的事（{c['reason']}）：{answer}")
    lines += owner_notes(task)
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


def report_file(p: Paths, task: dict, facts: str) -> Path:
    p.reports.mkdir(parents=True, exist_ok=True)
    path = p.reports / f"{task['id']}.md"
    if not path.exists():
        atomic_write(path, f"# {task['title']}\n\n- 任务：`{task['id']}`\n{facts}\n{task['detail']}\n".encode())
    return path


def spent(cost: float | None, usage: dict | None) -> list[str]:
    meta = []
    if cost is not None:
        meta.append(f"本轮约 ${cost:.2f}（按 API 价格计）")
    remaining = remaining_percent(usage)
    if remaining is not None:
        meta.append(f"剩余用量约 {remaining}%")
    return ["- " + " · ".join(meta)] if meta else []


def append_scout_report(p: Paths, task: dict, outcome: str, result_text: str, cost: float | None,
                        usage: dict | None) -> Path:
    path = report_file(p, task, f"- 工作区：`{task['workspace']}`\n")
    lines = [f"\n---\n\n## 选仓库 · {dt.datetime.now():%Y-%m-%d %H:%M} · {outcome}\n"] + spent(cost, usage)
    lines.append("\n### Agent 的判断\n")
    lines.append(result_text.strip() or "（没有内容）")
    with open(path, "a", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return path


def append_report(p: Paths, task: dict, outcome: str, result_text: str, cost: float | None,
                  usage: dict | None) -> Path:
    copy = (f"- 原仓库：`{task['repo']}`\n- 副本：`{task['worktree']}`\n"
            f"- 分支：`{task['branch']}`（本地，未推送）\n- 基准：`{task['base_commit']}`\n")
    path = report_file(p, task, copy)
    lines = [f"\n---\n\n## 第 {task['rounds']} 轮 · {dt.datetime.now():%Y-%m-%d %H:%M} · {outcome}\n"]
    if "- 副本：" not in path.read_text(encoding="utf-8", errors="replace"):
        lines.append(copy.rstrip())    # the report was started while the repository was being chosen
    lines += spent(cost, usage)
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


def untouched(task: dict) -> bool:
    """No commits and no edits in the copy: dropping it loses nothing."""
    worktree, base = task.get("worktree"), task.get("base_commit")
    if not worktree or not base or not Path(worktree).exists():
        return False
    ahead = git(worktree, "rev-list", "--count", f"{base}..HEAD")
    dirty = git(worktree, "status", "--porcelain")
    return (ahead.returncode == 0 and ahead.stdout.strip() == "0"
            and dirty.returncode == 0 and not dirty.stdout.strip())


def drop_copy(task: dict) -> None:
    """Removes an untouched copy and its local branch."""
    if task.get("worktree"):
        git(task["repo"], "worktree", "remove", "--force", task["worktree"], timeout=120)
    if task.get("branch"):
        git(task["repo"], "branch", "-D", task["branch"])


def first_line(text: str) -> str:
    for line in text.splitlines():
        line = line.strip().lstrip("#-* ").strip()
        if line and not (STATUS_LINE.match(line) or REPO_LINE.match(line) or BASE_LINE.match(line) or ASK_LINE.match(line)):
            return line[:120]
    return ""


class Stop(Exception):
    pass


def run_claude(p: Paths, cfg: dict, task_id: str, cmd: list[str], prompt: str, cwd: str, log_path: Path,
               should_stop, session_id: str | None = None, remember_session: bool = True):
    """Runs one headless Claude session to its end, or until `should_stop`
    names a reason. → (result event, session id, usage, stop reason, exit code)"""
    p.logs.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, PATH=login_path(), DEWDESK_AUTOPILOT="1", DEWDESK_AUTOPILOT_TASK=task_id)
    env.pop("CLAUDECODE", None)
    proc = subprocess.Popen(cmd, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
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
    result, usage, stop_reason = None, None, None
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
                    if remember_session:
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
    return result, session_id, usage, stop_reason, proc.returncode


def run_scout(p: Paths, cfg: dict, task_id: str, should_stop) -> str:
    """Decides, reading only, which repository of a workspace a task belongs
    to. Returns "scouted" once it has one, else the task's new status."""
    with board(p) as tasks:
        task = next((t for t in tasks if t["id"] == task_id), None)
        if task is None or task["status"] not in RUNNABLE:
            raise RuntimeError("任务已被移除或暂停")
        task["status"] = "running"
        task["last_result"] = "正在选仓库"
        task["updated_at"] = iso()
        snapshot = json.loads(json.dumps(task))
    set_visitor(p, cfg, snapshot, None)
    repositories = workspace_repositories(snapshot["workspace"])
    result, usage, stop_reason, returncode, text = None, None, None, None, ""
    if repositories:
        result, _, usage, stop_reason, returncode = run_claude(
            p, cfg, task_id, scout_command(p, cfg, snapshot, repositories), scout_prompt(snapshot),
            snapshot["workspace"], p.logs / f"{task_id}-scout.jsonl", should_stop, remember_session=False)
        text = (result or {}).get("result") or ""
    cost = (result or {}).get("total_cost_usd")
    declared = ([m.group(1).lower() for m in STATUS_LINE.finditer(text)] or [None])[-1]
    named = ([m.group(1) for m in REPO_LINE.finditer(text)] or [None])[-1]
    base = ([m.group(1) for m in BASE_LINE.finditer(text)] or [None])[-1]
    chosen = None
    if declared == "ready" and named:
        named = named.strip("`'\"<> ")
        if named.isdigit() and 1 <= int(named) <= len(repositories):
            chosen = repositories[int(named) - 1]
        else:    # only ever one of the repositories that were listed
            wanted = os.path.realpath(os.path.expanduser(named))
            chosen = next((r for r in repositories if wanted == r["main"] or wanted in r["checkouts"]), None)
    if chosen and not (base and git(chosen["main"], "rev-parse", "--verify", "--quiet", base + "^{commit}").returncode == 0):
        base = chosen["default"]
    notes = "\n".join(line for line in text.splitlines()
                      if not (STATUS_LINE.search(line) or REPO_LINE.match(line) or BASE_LINE.match(line))).strip()
    gave_back = False
    with board(p) as tasks:
        task = next((t for t in tasks if t["id"] == task_id), None)
        if task is None:          # removed by the owner meanwhile
            return "removed"
        task["cost_usd"] = round(float(task.get("cost_usd") or 0) + float(cost or 0), 4)
        summary = first_line(text)
        if not repositories:
            status, outcome, summary = "blocked", "工作区里没有找到 git 仓库", f"{task['workspace']} 下面没有 git 仓库"
        elif stop_reason:
            status = "paused" if task["status"] == "paused" else "queued"
            outcome = f"选仓库时停下（{stop_reason}）" + ("" if status == "paused" else "，下次再选")
        elif result is None or result.get("is_error"):
            task["failures"] = int(task.get("failures") or 0) + 1
            status = "failed" if task["failures"] >= 2 else "queued"
            outcome = "选仓库时出错" + ("，已停止" if status == "failed" else "，稍后重试")
            summary = summary or f"运行没有正常结束（退出码 {returncode}）"
        else:
            task["failures"] = 0
            for note in task.get("owner_notes", []):
                note["told"] = True
            if chosen:
                task.update(repo=chosen["main"], base_ref=base, scout=clean(notes, 1500))
                status, outcome = "queued", f"选定仓库 {chosen['name']}（从 {base} 开始），排队开工"
            elif declared == "skip" and task.get("source_note"):
                gave_back, status, outcome = True, "blocked", "不适合自主完成，已退回待办"
            else:
                status = "blocked"
                outcome = "卡住了" if declared in ("skip", "blocked") else "没能确定该在哪个仓库做"
        if task["status"] == "paused":
            status, gave_back = "paused", False
        task["status"] = status
        task["last_result"] = outcome
        if summary:
            task["last_summary"] = summary
        task["updated_at"] = iso()
        task["report"] = str(append_scout_report(p, task, outcome, text, cost, usage))
        final = json.loads(json.dumps(task))
        if gave_back:
            tasks.remove(task)
            mark_intake(p, task, "declined", summary or "Agent 认为这件事不适合靠改代码推进")
    if gave_back:
        set_visitor(p, cfg, final, None)
        return "declined"
    set_visitor(p, cfg, final, visitor_text(final))
    return "scouted" if final.get("repo") else final["status"]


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
    log_path = p.logs / f"{task_id}-r{snapshot['rounds']}.jsonl"
    result, session_id, usage, stop_reason, returncode = run_claude(
        p, cfg, task_id, cmd, prompt, snapshot["worktree"], log_path, should_stop, snapshot.get("session_id"))
    text = (result or {}).get("result") or ""
    cost = (result or {}).get("total_cost_usd")
    match = None
    for match in STATUS_LINE.finditer(text):
        pass
    declared = match.group(1).lower() if match else None
    # "Not something I can do in a copy": only a to-do nobody handed over can be
    # given back, and only when the copy is exactly as it was made.
    declined = (declared == "skip" and bool(snapshot.get("source_note")) and snapshot["rounds"] <= 1
                and not stop_reason and untouched(snapshot))
    if declared == "skip" and not declined:
        declared = "blocked"
    with board(p) as tasks:
        task = next((t for t in tasks if t["id"] == task_id), None)
        if task is None:          # removed by the owner while it ran
            return "removed"
        task["session_id"] = (result or {}).get("session_id") or session_id
        task["cost_usd"] = round(float(task.get("cost_usd") or 0) + float(cost or 0), 4)
        if result is not None:    # the agent has seen this round's decisions and notes
            for c in task["confirmations"]:
                if c["state"] in DECIDED:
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
                text = f"运行没有正常结束（退出码 {returncode}）。日志：{log_path}"
        else:
            task["failures"] = 0
            if pending or declared == "needs_confirmation":
                status, outcome = "needs_confirmation", "需要你确认"
                if not pending:
                    # Nothing to run: it is waiting for an answer. Say what it asked.
                    asked = ([m.group(1) for m in ASK_LINE.finditer(text)] or [None])[-1]
                    task["confirmations"].append({"id": uuid.uuid4().hex[:8], "command": "",
                                                  "reason": clean(asked or first_line(text) or "Agent 需要你答复后再继续", 600),
                                                  "tool": "question", "state": "pending", "requested_at": iso(),
                                                  "decided_at": None})
            elif declined:
                status, outcome = "blocked", "不适合自主完成，已退回待办"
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
        gave_back = declined and status == "blocked" and result is not None and not result.get("is_error")
        if gave_back:
            tasks.remove(task)
            mark_intake(p, task, "declined", summary or "Agent 认为这件事不适合在代码副本里做")
    if gave_back:
        set_visitor(p, cfg, final, None)
        drop_copy(final)
        return "declined"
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
    # A task in a folder of several repositories first has its repository chosen.
    scouting = not task.get("repo")
    doing = ("正在选仓库：" if scouting else "正在推进：") + task["title"]
    write_status(p, "running", doing, cfg, usage, task["id"])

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
        write_status(p, "running", doing, c, latest or usage, task["id"])
        return None

    try:
        status = (run_scout if scouting else run_round)(p, cfg, task["id"], should_stop)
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
    task = new_task(a.title, detail or "", a.repo, a.base, {"high": 2, "low": 0}.get(a.priority, 1),
                    a.project, a.parent_session, a.source_note)
    with board(p) as tasks:
        tasks.append(task)
        if task["source_note"]:
            # Handed over by the person, also one that was given back before.
            ledger = load_intake(p)
            ledger[task["source_note"]] = {"task": task["id"], "title": task["title"], "state": "taken", "at": iso()}
            save_intake(p, ledger)
    print(json.dumps({"result": "added", "id": task["id"]}, ensure_ascii=False))
    return 0


def cmd_intake(a) -> int:
    """Takes the owner's to-dos, best first, while there is room. Each is taken
    once: the ledger remembers it after its task is accepted, removed or given
    back, so nothing bounces between the two lists."""
    p = Paths(Path(a.state_dir))
    cfg = load_config(p)
    try:
        offered = json.loads(sys.stdin.read() or "[]")
    except ValueError:
        raise SystemExit("intake expects a JSON list on stdin")
    if not isinstance(offered, list):
        raise SystemExit("intake expects a JSON list on stdin")
    added, refused = [], []
    if cfg["enabled"] and cfg["auto_intake"]:
        with board(p) as tasks:
            ledger = load_intake(p)
            room = INTAKE_AHEAD - sum(1 for t in tasks if t.get("source_note") and t["status"] in RUNNABLE + ("running",))
            for item in offered[:500]:
                if room <= 0:
                    break
                if not isinstance(item, dict):
                    continue
                try:
                    note = link_id(item.get("note"), "note")
                    if not note or note.startswith(NOTE_PREFIX) or note in ledger:
                        continue
                    if not clean(item.get("title"), 120):
                        raise SystemExit("empty title")
                    task = new_task(str(item["title"]), str(item.get("detail") or ""),
                                    str(item.get("repo") or item.get("folder") or ""), None,
                                    max(0, min(2, int(item.get("priority", 1)))), item.get("project"),
                                    item.get("parent_session"), note)
                except (SystemExit, ValueError, TypeError, AttributeError, KeyError) as e:
                    refused.append({"note": str(item.get("note"))[:200], "reason": str(e)[:200]})
                    continue
                tasks.append(task)
                ledger[note] = {"task": task["id"], "title": task["title"], "state": "taken", "at": iso()}
                added.append({"note": note, "id": task["id"]})
                room -= 1
            if added:
                save_intake(p, ledger)
    print(json.dumps({"result": "intake", "added": added, "refused": refused}, ensure_ascii=False))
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
            waiting = [c for c in task["confirmations"] if c["state"] == "pending"]
            if task["status"] == "needs_confirmation" and waiting and not any(c["command"] for c in waiting):
                # It was waiting for an answer, and this is one. A command still needs its own approval.
                for c in waiting:
                    c.update(state="answered", decided_at=iso())
                task["status"] = "working" if task.get("session_id") else "queued"
            if task["status"] in ("review", "blocked", "paused", "failed"):
                task["status"] = "working" if task.get("session_id") else "queued"
                task["rounds"] = min(task["rounds"], max(0, cfg["max_rounds"] - 2))
        elif a.action == "accept":
            task["status"] = "accepted"
            mark_intake(p, task, "done")
        elif a.action == "link":
            # Only what was passed changes; an empty value clears that link.
            if a.project is None and a.parent_session is None:
                raise SystemExit("--project and/or --parent-session required")
            if a.project is not None:
                task["project"] = link_id(a.project, "project")
            if a.parent_session is not None:
                task["parent_session"] = link_id(a.parent_session, "parent session")
        elif a.action == "remove":
            if task["status"] == "running":
                raise SystemExit("pause the task first")
            tasks.remove(task)
            removed = task
            if task["status"] != "accepted":
                mark_intake(p, task, "returned")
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
        if a.auto_intake is not None:
            raw["auto_intake"] = a.auto_intake == "on"
        if a.max_rounds is not None:
            raw["max_rounds"] = a.max_rounds
        if a.model is not None:
            raw["model"] = a.model or None

    cfg = save_config(p, change) if any(v is not None for v in (a.enabled, a.threshold, a.auto_intake, a.max_rounds, a.model)) \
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
    ad.add_argument("--project", help="project (group) id this task belongs to")
    ad.add_argument("--parent-session", help="id of the session that coordinates this task")
    ad.add_argument("--source-note", help="id of the owner's to-do this task stands for")
    add("intake", cmd_intake, help="take the owner's to-dos (JSON list on stdin)")
    add("list", cmd_list, help="print the board")
    up = add("update", cmd_update, help="change a task")
    up.add_argument("task")
    up.add_argument("action", choices=["pause", "resume", "retry", "accept", "remove", "note", "link"])
    up.add_argument("--text")
    up.add_argument("--project")
    up.add_argument("--parent-session")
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
    cf.add_argument("--auto-intake", choices=["on", "off"])
    cf.add_argument("--max-rounds", type=int)
    cf.add_argument("--model")
    g = add("guard", cmd_guard, help="PreToolUse hook (internal)")
    g.add_argument("--task", required=True)
    g.add_argument("--worktree")
    g.add_argument("--scout", action="store_true")
    a = ap.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
