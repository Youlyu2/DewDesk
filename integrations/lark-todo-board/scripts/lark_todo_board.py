#!/usr/bin/env python3
"""Lark chat watcher + Dewdesk（原虚拟工位）「门外待办」board writer.

Deterministic plumbing only; deciding "is this a todo / is it done?" is the
judge's job (a Claude agent), never this script's.

  daemon   Resident service (launchd). Polls Lark as the user, files candidate
           messages into a durable inbox, and when the inbox is non-empty runs
           a tightly sandboxed headless Claude that may only call this script's
           `board`, `inbox` and `context` commands.
  watch    Same polling for an in-session Claude Code Monitor: prints one short
           `LARK_INBOX {...}` line when there is something to judge. Refuses to
           run while the daemon is active.
  inbox    show / ack. Messages stay in the inbox until the judge acks the batch
           it was shown, so a lost notification or a crashed judge loses nothing.
  board    list / add / done / log on
           ~/Library/Application Support/VirtualWorkplace/pending-notes.json,
           which the app hot-reloads. Only notes whose id starts with `lark-`
           are ever modified or removed; the user's own notes are read-only here.
  context  Read-only recent messages of one chat or thread, for the judge.
  service  install / uninstall / status of the launchd agent.
  mute     Ignore (or --unmute) a chat.
"""
from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

APP_DIR = Path(os.environ.get("VW_APP_DIR", Path.home() / "Library/Application Support/VirtualWorkplace"))
NOTES = APP_DIR / "pending-notes.json"
STATE_DIR = APP_DIR / "LarkTodo"
STATE = STATE_DIR / "state.json"
LOCK = STATE_DIR / "board.lock"
DAEMON_LOCK = STATE_DIR / "daemon.lock"
STATUS = STATE_DIR / "status.json"
DAEMON_LOG = STATE_DIR / "daemon.log"
JUDGE_LOG = STATE_DIR / "judge.log"
JUDGE_CWD = STATE_DIR / "judge-cwd"
CONFIG = STATE_DIR / "config.json"   # {"enabled": bool, "model": id}; the Dewdesk app writes this

SCRIPT = Path(__file__).resolve()
SKILL_DIR = SCRIPT.parent.parent
JUDGE_PROMPT = SKILL_DIR / "judge-prompt.md"

SERVICE_LABEL = "com.dewdesk.lark-todo-board"
PLIST = Path.home() / "Library/LaunchAgents" / f"{SERVICE_LABEL}.plist"

MAX_TEXT = 2000          # PendingNote.maximumTextLength
APPLE_EPOCH = 978307200  # Swift JSONEncoder default Date = seconds since 2001-01-01
ID_PREFIX = "lark-"
SEEN_KEEP = 6000
OVERLAP = 600            # re-scan 10 min back: the search index lags a little
MAX_LOOKBACK = 72 * 3600
THREAD_CAP = 15          # context messages per chat per poll
BATCH_CAP = 40           # messages shown to the judge at once
REMIND_AFTER = 900       # watch mode: re-announce an unacked inbox after 15 min
MAX_ATTEMPTS = 3         # daemon: give up on a message the judge never acks
HEAT_WINDOW = 24 * 3600  # discussion heat = messages in the visitor's conversation over the last day
HEAT_CAP = 500           # timestamps remembered per conversation
PRIORITIES = {"p0": 2, "p1": 1, "p2": 0}          # PendingNote.priority; p1 is stored as absent
PRIORITY_ALIASES = {"high": "p0", "normal": "p1", "low": "p2"}   # the names used before P0/P1/P2


def priority_level(value: str) -> str:
    """argparse type: p0/p1/p2 in any case; the older names still work."""
    key = value.strip().lower()
    return PRIORITY_ALIASES.get(key, key)
# Triage runs on Opus by the user's choice; Fable is kept for development.
DEFAULT_JUDGE_MODEL = "claude-opus-5-5"
# What the app's model menu offers. Deliberately no Haiku-class model: the
# judge's output is acted on, so it never runs on a weak model.
# Daily spending caps the app's menu offers (USD at API prices; 0 = no cap).
DAILY_BUDGETS = [0, 1, 3, 10]
DOC_EVENT = "drive.notice.comment_add_v1"
# Overridable so the consumer loop can be exercised without a live subscription.
DOC_EVENT_CMD = ["lark-cli", "event", "consume", DOC_EVENT, "--as", "user"]
JUDGE_MODELS = [
    {"id": "claude-opus-5-5", "name": "Opus 5.5"},
    {"id": "claude-fable-5-2", "name": "Fable 5.2"},
    {"id": "claude-sonnet-5-5", "name": "Sonnet 5.5（更省额度）"},
]

# Bot cards that usually *are* something the user must act on. Other bot/app
# messages only pass when their chat already has a Lark visitor on the board.
DEFAULT_BOT_KEEP = ["待交互", "待审批", "待处理", "待确认", "请审批", "需要你", "请及时处理", "review request", "Review Request"]


# ----------------------------------------------------------------------------- utils

def now() -> float:
    return time.time()


def iso(ts: float) -> str:
    return dt.datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


def emit(prefix: str, payload) -> None:
    sys.stdout.write(f"{prefix} {json.dumps(payload, ensure_ascii=False)}\n")
    sys.stdout.flush()


def log(msg: str) -> None:
    sys.stderr.write(f"[{iso(now())}] {msg}\n")
    sys.stderr.flush()


def append_log(path: Path, text: str, limit: int = 1_000_000) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        if path.exists() and path.stat().st_size > limit:
            os.replace(path, path.with_suffix(path.suffix + ".1"))
    except OSError:
        pass
    with open(path, "a") as f:
        f.write(text if text.endswith("\n") else text + "\n")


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


@contextmanager
def locked():
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with open(LOCK, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def load_state() -> dict:
    try:
        s = json.loads(STATE.read_text())
    except FileNotFoundError:
        s = {}
    s.setdefault("checkpoint", None)
    s.setdefault("seen", [])         # fully handled message ids (noise or acked)
    s.setdefault("inbox", {})        # message_id -> candidate awaiting the judge
    s.setdefault("batches", {})      # batch id -> message ids shown by `inbox show`
    s.setdefault("attempts", {})     # message_id -> judge runs that left it unacked
    s.setdefault("dead", [])         # given up after MAX_ATTEMPTS
    s.setdefault("queue", [])        # legacy overflow from the old 8-visitor cap
    s.setdefault("meta", {})         # note id -> {chat_id, chat, sender, link, source_ids}
    s.setdefault("log", [])          # board actions, newest last
    s.setdefault("done", [])
    s.setdefault("me", None)
    s.setdefault("bot_keep", DEFAULT_BOT_KEEP)
    s.setdefault("muted_chats", [])
    s.setdefault("last_announce", 0)
    s.setdefault("usage", {})        # {"day": "YYYY-MM-DD", "runs": n, "cost_usd": x}
    s.setdefault("activity", {})     # conversation scope -> message times (epoch) within HEAT_WINDOW
    return s


def save_state(s: dict) -> None:
    s["seen"] = s["seen"][-SEEN_KEEP:]
    s["log"] = s["log"][-300:]
    s["done"] = s["done"][-200:]
    s["dead"] = s["dead"][-200:]
    floor = now() - HEAT_WINDOW
    s["activity"] = {k: kept for k, v in s.get("activity", {}).items()
                     if (kept := sorted(t for t in v if t >= floor)[-HEAT_CAP:])}
    atomic_write(STATE, json.dumps(s, ensure_ascii=False, indent=1).encode())


def run_cli(args: list[str], timeout: int = 120) -> tuple[int, str, str]:
    p = subprocess.run(["lark-cli", *args], capture_output=True, text=True, timeout=timeout,
                       stdin=subprocess.DEVNULL)
    return p.returncode, p.stdout, p.stderr


def whoami() -> dict:
    with locked():
        state = load_state()
    if state.get("me"):
        return state["me"]
    rc, out, err = run_cli(["auth", "status"], timeout=30)
    user = json.loads(out)["identities"]["user"]
    me = {"open_id": user["openId"], "name": user["userName"]}
    with locked():
        state = load_state()
        state["me"] = me
        save_state(state)
    return me


def parse_duration(s: str) -> float:
    m = re.fullmatch(r"(\d+)([smhd])", s.strip())
    if not m:
        raise SystemExit(f"bad duration: {s} (use e.g. 30m, 2h)")
    return int(m.group(1)) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2)]


# ----------------------------------------------------------------------------- polling

def search(start: float, end: float, depth: int = 0) -> list[dict]:
    """All messages the user can see in [start, end]; splits the window when a page cap truncates it."""
    rc, out, err = run_cli([
        "im", "+messages-search", "--as", "user",
        "--start", iso(start), "--end", iso(end),
        "--page-size", "50", "--page-limit", "10",
        "--format", "json", "--no-reactions",
    ])
    if rc != 0:
        raise RuntimeError(f"lark-cli exit {rc}: {(err or out).strip()[-400:]}")
    data = json.loads(out)
    if not data.get("ok", True):
        raise RuntimeError(json.dumps(data.get("error"), ensure_ascii=False)[:400])
    body = data.get("data") or {}
    messages = body.get("messages") or []
    if body.get("has_more") and end - start > 300 and depth < 8:
        mid = (start + end) / 2
        merged = {m.get("message_id"): m for m in search(start, mid, depth + 1) + search(mid, end, depth + 1)}
        return list(merged.values())
    if body.get("has_more"):
        log(f"search window {iso(start)}..{iso(end)} still truncated; some messages may be missed")
    return messages


CARD_TITLE = re.compile(r'<card title="([^"]*)"')


def classify(m: dict, me: dict, state: dict) -> str | None:
    """Why a message is a primary candidate, or None."""
    sender = m.get("sender") or {}
    content = m.get("content") or ""
    is_me = sender.get("id") == me["open_id"] or sender.get("name") == me["name"]
    if sender.get("sender_type") != "user":
        title = (CARD_TITLE.search(content) or [None, ""])[1] if content else ""
        head = title or content[:200]
        if m.get("chat_type") == "p2p" and any(k in head for k in state["bot_keep"]):
            return "bot_action"
        return None
    if is_me:
        return "mine"            # commitments ("我来看") and completions ("approve啦")
    if m.get("chat_type") == "p2p":
        return "dm"
    if f"@{me['name']}" in content:
        return "at_me"
    return None


def compact(m: dict, why: str) -> dict:
    sender = m.get("sender") or {}
    content = (m.get("content") or "").strip()
    cap = 1200 if why == "thread" else 4000
    if len(content) > cap:
        content = content[:cap] + "…"
    return {
        "why": why,
        "message_id": m.get("message_id"),
        "time": m.get("create_time"),
        "chat_type": m.get("chat_type"),
        "chat": m.get("chat_name") or (m.get("chat_partner") or {}).get("name") or "",
        "chat_id": m.get("chat_id"),
        "from": sender.get("name"),
        "from_type": sender.get("sender_type"),
        "type": m.get("msg_type"),
        "content": content,
        "link": m.get("message_app_link"),
    }


THREAD_ID = re.compile(r"open_thread_id=(omt_[A-Za-z0-9]+)")


def scope_of(chat_id: str | None, chat_type: str | None, link: str | None) -> str | None:
    """Conversation a follow-up must share to count as context: the whole chat,
    or just one topic inside a busy topic group."""
    if not chat_id:
        return None
    t = THREAD_ID.search(link or "") if chat_type == "topic" else None
    return f"{chat_id}#{t.group(1)}" if t else chat_id


def tracked_scopes(state: dict) -> set[str]:
    """Conversations that already have a Lark visitor: follow-ups there may close it."""
    try:
        on_board = {n["id"] for n in read_notes()}
    except Exception:
        on_board = set()
    scopes = {scope_of(meta.get("chat_id"), meta.get("chat_type"), meta.get("link"))
              for nid, meta in state["meta"].items() if nid in on_board}
    return scopes - {None}


def note_activity(state: dict, scope: str | None, when: float) -> None:
    if scope:
        state["activity"].setdefault(scope, []).append(int(when))


def apply_heat(notes: list[dict], state: dict) -> bool:
    """Write each Lark visitor's discussion heat onto its note. True when something changed.
    Hand-written notes are left alone."""
    floor, changed = now() - HEAT_WINDOW, False
    for n in notes:
        meta = state["meta"].get(n.get("id"))
        if not meta or not str(n.get("id", "")).startswith(ID_PREFIX):
            continue
        scope = scope_of(meta.get("chat_id"), meta.get("chat_type"), meta.get("link"))
        heat = sum(1 for t in state["activity"].get(scope, []) if t >= floor) if scope else 0
        if int(n.get("heat") or 0) != heat:
            changed = True
            if heat:
                n["heat"] = heat
            else:
                n.pop("heat", None)
    return changed


def sync_heat() -> bool:
    with locked():
        notes, state = read_notes(), load_state()
        if not apply_heat(notes, state):
            return False
        write_notes(notes)
    return True


def poll_once(lookback: float) -> tuple[int, int]:
    """Search new messages and file candidates into the inbox. Returns (new, pending)."""
    me = whoami()
    with locked():
        first = load_state()
    checkpoint = first["checkpoint"]
    end = now()
    start = (checkpoint - OVERLAP) if checkpoint else end - lookback
    start = max(start, end - MAX_LOOKBACK)
    messages = search(start, end)          # network, outside the lock
    earlier = None
    if first.get("activity_since") is None and start > end - HEAT_WINDOW:
        try:                               # once: seed discussion heat with the day before this poll
            earlier = search(end - HEAT_WINDOW, start)
        except Exception as e:
            log(f"heat backfill postponed: {e}")
    with locked():
        state = load_state()
        seen, inbox = set(state["seen"]), state["inbox"]
        muted = set(state["muted_chats"])
        fresh = [m for m in messages
                 if m.get("message_id") and m["message_id"] not in seen and m["message_id"] not in inbox]
        primary: dict[str, str] = {}
        for m in fresh:
            if m.get("deleted") or m.get("chat_id") in muted:
                continue
            why = classify(m, me, state)
            if why:
                primary[m["message_id"]] = why
        def scope(m: dict) -> str | None:
            return scope_of(m.get("chat_id"), m.get("chat_type"), m.get("message_app_link"))
        hot = tracked_scopes(state) | {scope(m) for m in fresh if m["message_id"] in primary}
        known = {m["message_id"] for m in fresh}
        backfill = [m for m in earlier or [] if m.get("message_id") and m["message_id"] not in known]
        if earlier is not None or start <= end - HEAT_WINDOW:
            state["activity_since"] = end - HEAT_WINDOW
        for m in fresh + backfill:   # every message counts toward its conversation's heat, judged or not
            if not m.get("deleted") and m.get("chat_id") not in muted:
                try:
                    when = parse_time(m.get("create_time"))
                except Exception:
                    when = end
                note_activity(state, scope(m), min(when, end))
        per_chat: dict[str, int] = {}
        new = 0
        for m in sorted(fresh, key=lambda x: x.get("create_time") or "", reverse=True):
            mid, chat = m["message_id"], m.get("chat_id")
            why = primary.get(mid)
            if not why and scope(m) in hot and chat not in muted and not m.get("deleted"):
                if per_chat.get(chat, 0) < THREAD_CAP:
                    per_chat[chat] = per_chat.get(chat, 0) + 1
                    why = "thread"   # same chat as a visitor/candidate: may answer or close it
            if why:
                inbox[mid] = compact(m, why)
                new += 1
            else:
                state["seen"].append(mid)
        state["checkpoint"] = end
        save_state(state)
        try:                         # heat also cools down when a conversation goes quiet
            notes = read_notes()
            if apply_heat(notes, state):
                write_notes(notes)
        except Exception as e:
            log(f"heat not updated: {e}")
        return new, len(inbox)


def daemon_running() -> bool:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with open(DAEMON_LOCK, "a+") as fh:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(fh, fcntl.LOCK_UN)
        return False


def cmd_watch(a) -> int:
    if daemon_running():
        emit("LARK_DAEMON_ACTIVE", {"note": "launchd daemon is already watching; not starting a second watcher"})
        return 0
    lookback = parse_duration(a.since)
    failures, reported = 0, False
    while True:
        try:
            new, pending = poll_once(lookback)
            log(f"poll ok, {new} new, {pending} pending")
            with locked():
                state = load_state()
                due = pending and (new or now() - state["last_announce"] > REMIND_AFTER)
                if due:
                    state["last_announce"] = now()
                    save_state(state)
            if due:
                emit("LARK_INBOX", {"new": new, "pending": pending})
            if reported:
                emit("LARK_OK", {"recovered_after": failures})
            failures, reported = 0, False
        except Exception as e:  # keep the monitor alive across transient failures
            failures += 1
            log(f"poll failed ({failures}): {e}")
            if failures >= 3 and not reported:
                emit("LARK_ERR", {"failures": failures, "error": str(e)[:400]})
                reported = True
        if a.once:
            return 0
        time.sleep(a.interval if failures == 0 else min(600, a.interval * (2 ** min(failures, 4))))


# ----------------------------------------------------------------------------- inbox

def cmd_inbox_show(a) -> int:
    with locked():
        state = load_state()
        items = sorted(state["inbox"].values(), key=lambda x: x.get("time") or "")
        shown = items[:BATCH_CAP]
        batch = uuid.uuid4().hex[:8]
        state["batches"] = dict(list(state["batches"].items())[-4:])
        state["batches"][batch] = [x["message_id"] for x in shown]
        save_state(state)
    print(json.dumps({"batch": batch, "count": len(shown), "more": len(items) - len(shown),
                      "messages": shown}, ensure_ascii=False, indent=1))
    return 0


def cmd_inbox_ack(a) -> int:
    with locked():
        state = load_state()
        ids = state["batches"].pop(a.batch, None)
        if ids is None:
            print(json.dumps({"result": "unknown_batch", "pending": len(state["inbox"])}))
            return 1
        for mid in ids:
            if state["inbox"].pop(mid, None) is not None:
                state["seen"].append(mid)
            state["attempts"].pop(mid, None)
        save_state(state)
    print(json.dumps({"result": "acked", "count": len(ids), "pending": len(state["inbox"])}))
    return 0


# ----------------------------------------------------------------------------- board

def read_notes() -> list[dict]:
    try:
        raw = NOTES.read_bytes()
    except FileNotFoundError:
        return []
    notes = json.loads(raw)
    if not isinstance(notes, list):
        raise SystemExit(f"{NOTES} is not a list; refusing to touch it")
    return notes


def write_notes(notes: list[dict]) -> None:
    ids = [n["id"] for n in notes]
    slots = [n["slot"] for n in notes if n.get("slot") is not None]
    assert len(ids) == len(set(ids)) and len(slots) == len(set(slots))
    atomic_write(NOTES, json.dumps(notes, ensure_ascii=False).encode())


def free_slot(notes: list[dict]) -> int:
    used = {n.get("slot") for n in notes}
    slot = 0
    while slot in used:
        slot += 1
    return slot


def note_id(source_id: str) -> str:
    sid = source_id.strip()
    nid = sid if sid.startswith(ID_PREFIX) else ID_PREFIX + sid
    if not re.fullmatch(r"[A-Za-z0-9_.:-]{1,120}", nid):
        raise SystemExit(f"bad id: {source_id!r}")
    return nid


def to_apple(ts: float) -> float:
    return ts - APPLE_EPOCH


def from_apple(v: float) -> float:
    return v + APPLE_EPOCH


def parse_time(s: str | None) -> float:
    if not s:
        return now()
    s = s.strip()
    if re.fullmatch(r"\d+(\.\d+)?", s):
        v = float(s)
        return v / 1000 if v > 1e11 else v
    for fmt in ("%Y-%m-%d %H:%M", "%Y-%m-%d %H:%M:%S"):
        try:
            return dt.datetime.strptime(s, fmt).timestamp()
        except ValueError:
            pass
    return dt.datetime.fromisoformat(s).timestamp()


def clean_text(t: str) -> str:
    t = t.replace("\\n", "\n").strip()
    if not t:
        raise SystemExit("empty text")
    return t if len(t) <= MAX_TEXT else t[: MAX_TEXT - 1] + "…"


def promote(notes: list[dict], state: dict) -> list[str]:
    moved = []
    while state["queue"]:
        q = state["queue"].pop(0)
        notes.append({"id": q["id"], "text": q["text"], "createdAt": q["createdAt"], "slot": free_slot(notes)})
        moved.append(q["id"])
    return moved


def record(state: dict, action: str, nid: str, text: str, reason: str = "") -> None:
    state["log"].append({"at": iso(now()), "action": action, "id": nid,
                         "title": text.split("\n")[0][:80], **({"reason": reason} if reason else {})})


def cmd_list(a) -> int:
    with locked():
        notes, state = read_notes(), load_state()
    projects = read_projects()
    names = {p["id"]: p["name"] for p in projects}
    out = {"projects": [p["name"] for p in projects], "board": []}
    for n in sorted(notes, key=lambda n: n["createdAt"]):
        out["board"].append({
            "id": n["id"], "origin": "lark" if n["id"].startswith(ID_PREFIX) else "manual",
            "since": iso(from_apple(n["createdAt"])), "text": n["text"],
            "priority": {2: "p0", 0: "p2"}.get(n.get("priority"), "p1"), "heat": int(n.get("heat") or 0),
            "project": names.get(n.get("project")),
            **({"meta": state["meta"][n["id"]]} if n["id"] in state["meta"] else {}),
        })
    print(json.dumps(out, ensure_ascii=False, indent=1))
    return 0


CLAUDE_CONFIG = Path(os.environ.get("DEWDESK_CLAUDE_CONFIG",
                                    Path.home() / "Library/Application Support/Claude/claude_desktop_config.json"))


def read_projects() -> list[dict]:
    """The Claude desktop sidebar's groups, which are the person's projects. Read-only."""
    try:
        if CLAUDE_CONFIG.stat().st_size > 8 * 1024 * 1024:
            return []
        scopes = json.loads(CLAUDE_CONFIG.read_text())["preferences"]["epitaxyPrefs"]["dframe-group-scopes"]
    except Exception:
        return []
    out, seen = [], set()
    for key in sorted(scopes):
        for g in (scopes[key] or {}).get("groups") or []:
            gid, name = g.get("id"), g.get("name")
            if isinstance(gid, str) and re.fullmatch(r"cg-[A-Za-z0-9_-]{1,77}", gid) and isinstance(name, str) \
                    and g.get("mode", "code") == "code" and gid not in seen:
                seen.add(gid)
                out.append({"id": gid, "name": name.strip()[:80]})
    return out


def resolve_project(value: str | None) -> str | None:
    """A group id or an exact group name -> group id; anything else -> None."""
    if not value:
        return None
    for p in read_projects():
        if value in (p["id"], p["name"]):
            return p["id"]
    return None


def cmd_add(a) -> int:
    nid = note_id(a.id)
    text = clean_text(a.text)
    created = to_apple(parse_time(a.created_at))
    with locked():
        notes, state = read_notes(), load_state()
        meta = state["meta"].setdefault(nid, {})
        # Fill conversation details from the inbox copy of the source message,
        # so follow-ups are tracked even if the judge omits an argument.
        src = state["inbox"].get(nid[len(ID_PREFIX):], {})
        for k, v in (("chat_id", src.get("chat_id")), ("chat", src.get("chat")), ("sender", src.get("from")),
                     ("link", src.get("link")), ("chat_type", src.get("chat_type")), ("doc", src.get("doc"))):
            if v and not meta.get(k):
                meta[k] = v
        for k in ("chat_id", "chat", "sender", "link"):
            v = getattr(a, k)
            if v:
                meta[k] = v
        meta.setdefault("source_ids", [])
        for sid in a.also or []:
            if sid not in meta["source_ids"]:
                meta["source_ids"].append(sid)
        existing = next((n for n in notes if n["id"] == nid), None)
        if existing:
            existing["text"] = text
            result = "updated"
        else:
            existing = {"id": nid, "text": text, "createdAt": created, "slot": free_slot(notes)}
            notes.append(existing)
            result = "added"
        if a.priority:               # an update without --priority keeps the current level
            set_priority(existing, a.priority)
        project = resolve_project(a.project)
        if project:                  # an update without --project keeps the current one
            existing["project"] = project
        promote(notes, state)
        apply_heat(notes, state)
        write_notes(notes)
        record(state, result, nid, text)
        save_state(state)
    print(json.dumps({"result": result, "id": nid, "board": len(notes)}, ensure_ascii=False))
    return 0


def set_priority(note: dict, level: str) -> None:
    if PRIORITIES[level] == PRIORITIES["p1"]:
        note.pop("priority", None)
    else:
        note["priority"] = PRIORITIES[level]


def cmd_priority(a) -> int:
    nid = note_id(a.id)              # always lark-…: hand-written notes cannot be addressed
    with locked():
        notes, state = read_notes(), load_state()
        note = next((n for n in notes if n["id"] == nid), None)
        if note:
            set_priority(note, a.level)
            write_notes(notes)
            record(state, f"priority:{a.level}", nid, note["text"], a.reason or "")
            save_state(state)
    print(json.dumps({"result": "updated" if note else "not_found", "id": nid, "priority": a.level}, ensure_ascii=False))
    return 0 if note else 1


def cmd_done(a) -> int:
    nid = note_id(a.id)
    with locked():
        notes, state = read_notes(), load_state()
        gone = next((n for n in notes if n["id"] == nid), None)
        if gone:
            notes = [n for n in notes if n["id"] != nid]
            promote(notes, state)
            write_notes(notes)
            meta = state["meta"].pop(nid, None)
            state["done"].append({"id": nid, "at": iso(now()), "reason": a.reason or "", "text": gone["text"],
                                  "createdAt": gone["createdAt"], **({"meta": meta} if meta else {})})
            record(state, "done", nid, gone["text"], a.reason or "")
            save_state(state)
    print(json.dumps({"result": "removed" if gone else "not_found", "id": nid}, ensure_ascii=False))
    return 0 if gone else 1


def cmd_log(a) -> int:
    with locked():
        state = load_state()
    print(json.dumps({"actions": state["log"][-a.n:], "gave_up": state["dead"][-5:]}, ensure_ascii=False, indent=1))
    return 0


def cmd_mute(a) -> int:
    with locked():
        state = load_state()
        if a.unmute:
            state["muted_chats"] = [c for c in state["muted_chats"] if c != a.chat_id]
        elif a.chat_id not in state["muted_chats"]:
            state["muted_chats"].append(a.chat_id)
        save_state(state)
    print(json.dumps({"muted_chats": state["muted_chats"]}))
    return 0


# ----------------------------------------------------------------------------- context (read-only)

def cmd_context(a) -> int:
    limit = str(max(1, min(a.limit, 30)))
    if a.thread:
        if not re.fullmatch(r"omt_[A-Za-z0-9]+", a.thread):
            raise SystemExit("bad thread id")
        args = ["im", "+threads-messages-list", "--as", "user", "--thread", a.thread]
    else:
        if not a.chat_id or not re.fullmatch(r"oc_[A-Za-z0-9]+", a.chat_id):
            raise SystemExit("need --chat-id oc_… or --thread omt_…")
        args = ["im", "+chat-messages-list", "--as", "user", "--chat-id", a.chat_id]
    rc, out, err = run_cli(args + ["--order", "desc", "--page-size", limit, "--format", "json", "--no-reactions"])
    if rc != 0:
        print(json.dumps({"error": (err or out).strip()[-300:]}, ensure_ascii=False))
        return 1
    data = (json.loads(out).get("data") or {})
    rows = []
    for m in reversed(data.get("messages") or data.get("items") or []):
        content = (m.get("content") or "").strip()
        rows.append({"time": m.get("create_time"), "from": (m.get("sender") or {}).get("name"),
                     "message_id": m.get("message_id"),
                     "content": content if len(content) <= 1200 else content[:1200] + "…"})
    print(json.dumps({"messages": rows}, ensure_ascii=False, indent=1))
    return 0


# ----------------------------------------------------------------------------- daemon

def read_config() -> dict:
    try:
        cfg = json.loads(CONFIG.read_text())
        if not isinstance(cfg, dict):
            cfg = {}
    except Exception:
        cfg = {}
    model = cfg.get("model")
    budget = cfg.get("daily_budget_usd")
    return {"enabled": cfg.get("enabled") is not False,
            "model": model if model in {m["id"] for m in JUDGE_MODELS} else None,
            "daily_budget_usd": budget if budget in DAILY_BUDGETS else 0}


def write_config(**fields) -> dict:
    try:
        cfg = json.loads(CONFIG.read_text())
        if not isinstance(cfg, dict):
            cfg = {}
    except Exception:
        cfg = {}
    cfg.update({k: v for k, v in fields.items() if v is not None})
    atomic_write(CONFIG, json.dumps(cfg, ensure_ascii=False, indent=1).encode())
    return cfg


def config_stamp() -> float:
    try:
        return CONFIG.stat().st_mtime
    except OSError:
        return 0.0


_status_lock = threading.Lock()


def write_status(**fields) -> None:
    with _status_lock:   # the doc-comment thread reports here too
        try:
            cur = json.loads(STATUS.read_text())
        except Exception:
            cur = {}
        cur.update(fields)
        atomic_write(STATUS, json.dumps(cur, ensure_ascii=False, indent=1).encode())


def usage_today(add_cost: float | None = None) -> dict:
    """Today's judge runs and API-price cost; pass add_cost to record one more run."""
    day = dt.date.today().isoformat()
    with locked():
        state = load_state()
        usage = dict(state["usage"]) if state["usage"].get("day") == day else {"day": day, "runs": 0, "cost_usd": 0.0}
        if add_cost is not None:
            usage["runs"] += 1
            usage["cost_usd"] = round(usage["cost_usd"] + add_cost, 4)
        if usage != state["usage"]:
            state["usage"] = usage
            save_state(state)
    return usage


# ----------------------------------------------------------------------------- doc comments

def reply_text(reply: dict) -> str:
    parts = []
    for el in ((reply.get("content") or {}).get("elements") or []):
        if el.get("text_run"):
            parts.append(el["text_run"].get("text") or "")
        elif el.get("person"):
            parts.append("@某人")
        elif el.get("docs_link"):
            parts.append(el["docs_link"].get("url") or "")
    return "".join(parts).strip()


def fetch_comment(token: str, ftype: str, comment_id: str) -> dict | None:
    rc, out, err = run_cli(["drive", "+batch-query-comments", "--as", "user", "--token", token, "--type", ftype,
                            "--comment-ids", comment_id, "--format", "json"], timeout=60)
    if rc != 0:
        return None
    items = (json.loads(out).get("data") or {}).get("items") or []
    return items[0] if items else None


def doc_meta(token: str, ftype: str) -> tuple[str, str | None]:
    rc, out, err = run_cli(["drive", "metas", "batch_query", "--as", "user", "--data", json.dumps(
        {"request_docs": [{"doc_token": token, "doc_type": ftype}], "with_url": True})], timeout=60)
    try:
        meta = ((json.loads(out).get("data") or {}).get("metas") or [{}])[0]
        return meta.get("title") or f"{ftype} 文档", meta.get("url")
    except Exception:
        return f"{ftype} 文档", None


def comment_thread(comment: dict, me: dict, limit: int = 6) -> str:
    lines = []
    if comment.get("quote"):
        lines.append(f"被评论的原文：{comment['quote'][:300]}")
    for r in ((comment.get("reply_list") or {}).get("replies") or [])[-limit:]:
        who = "我" if r.get("user_id") == me["open_id"] else "对方"
        lines.append(f"{who}：{reply_text(r)[:600]}")
    return "\n".join(lines)


def doc_item(event: dict, me: dict) -> dict | None:
    """Inbox entry for one doc-comment notice (the event carries ids only)."""
    token, ftype, cid = event.get("file_token"), event.get("file_type"), event.get("comment_id")
    if not (token and ftype and cid) or event.get("from_open_id") == me["open_id"]:
        return None
    comment = fetch_comment(token, ftype, cid) or {}
    title, url = doc_meta(token, ftype)
    try:
        when = dt.datetime.fromtimestamp(int(event.get("timestamp")) / 1000).strftime("%Y-%m-%d %H:%M")
    except Exception:
        when = dt.datetime.now().strftime("%Y-%m-%d %H:%M")
    eid = re.sub(r"[^A-Za-z0-9_.-]", "", str(event.get("event_id") or uuid.uuid4().hex))[:60]
    return {
        "why": "doc_comment", "message_id": f"doc-{eid}", "time": when,
        "chat_type": "doc", "chat": title, "chat_id": f"doc:{token}:{cid}",
        "from": "文档评论", "from_type": event.get("from_user_type") or "user",
        "type": event.get("notice_type"), "mentioned": bool(event.get("is_mentioned")),
        "content": comment_thread(comment, me) or "（评论内容读取失败，请打开文档查看）",
        "link": f"{url}?preview_comment_id={cid}" if url else None,
        "doc": {"token": token, "type": ftype, "comment_id": cid},
    }


def file_inbox(item: dict) -> bool:
    with locked():
        state = load_state()
        mid = item["message_id"]
        if mid in state["inbox"] or mid in set(state["seen"]):
            return False
        state["inbox"][mid] = item
        if item.get("why") == "doc_comment":
            note_activity(state, item.get("chat_id"), now())
        save_state(state)
    return True


def check_doc_visitors(me: dict) -> int:
    """Doc-comment visitors can be closed when the comment is resolved or the user has replied."""
    with locked():
        state = load_state()
        on_board = {n["id"] for n in read_notes()}
        tracked = {nid: meta for nid, meta in state["meta"].items() if nid in on_board and meta.get("doc")}
    filed = 0
    for nid, meta in tracked.items():
        doc = meta["doc"]
        comment = fetch_comment(doc["token"], doc["type"], doc["comment_id"])
        if not comment:
            continue
        replies = (comment.get("reply_list") or {}).get("replies") or []
        base = {"time": dt.datetime.now().strftime("%Y-%m-%d %H:%M"), "chat_type": "doc", "chat": meta.get("chat") or "",
                "chat_id": meta.get("chat_id"), "from": "文档评论", "from_type": "app", "type": "status",
                "link": meta.get("link"), "content": comment_thread(comment, me), "visitor": nid}
        if comment.get("is_solved"):
            filed += file_inbox({**base, "why": "doc_comment_solved", "message_id": f"docsolved-{doc['comment_id']}"})
        elif replies and replies[-1].get("user_id") == me["open_id"]:
            filed += file_inbox({**base, "why": "doc_comment_replied",
                                 "message_id": f"docreply-{replies[-1].get('reply_id')}"})
    return filed


class DocCommentSource(threading.Thread):
    """Real-time notices for doc comments that @ the user or reply in their threads.
    Needs the lark-cli app to subscribe the event in the developer console once;
    until then this reports `needs_setup` with the link and retries occasionally."""

    def __init__(self, me: dict):
        super().__init__(daemon=True)
        self.me = me

    def run(self) -> None:
        while True:
            try:
                state = self.consume_once()
            except Exception as e:
                state = {"state": "stopped", "message": str(e)[:300]}
            write_status(doc_comments=state)
            append_log(DAEMON_LOG, f"[{iso(now())}] doc comments: {json.dumps(state, ensure_ascii=False)}")
            time.sleep(1800 if state["state"] == "needs_setup" else 120)

    def consume_once(self) -> dict:
        # stdin stays open: `event consume` treats EOF as a shutdown signal, which is
        # also how it stops cleanly when this daemon exits.
        p = subprocess.Popen(DOC_EVENT_CMD, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True)
        err: list[str] = []

        def read_err() -> None:
            for line in p.stderr:
                err.append(line)
                if "[event] ready" in line:
                    write_status(doc_comments={"state": "listening", "since": iso(now())})
        threading.Thread(target=read_err, daemon=True).start()
        for line in p.stdout:
            try:
                item = doc_item(json.loads(line), self.me)
                if item and file_inbox(item):
                    append_log(DAEMON_LOG, f"[{iso(now())}] doc comment notice filed: {item['chat']}")
            except Exception as e:
                append_log(DAEMON_LOG, f"[{iso(now())}] doc comment notice failed: {e}")
        p.wait()
        time.sleep(0.2)
        text = "".join(err)
        try:
            envelope = json.loads(text[text.index("{"): text.rindex("}") + 1]).get("error") or {}
        except Exception:
            envelope = {}
        if envelope.get("subtype") in ("failed_precondition", "missing_scope") or envelope.get("type") == "auth":
            return {"state": "needs_setup", "message": (envelope.get("message") or "")[:300],
                    "hint": (envelope.get("hint") or "")[:600]}
        return {"state": "stopped", "message": (envelope.get("message") or text.strip()[-300:])}


def judge_command(model: str, effort: str) -> list[str]:
    py, s = sys.executable, str(SCRIPT)
    prompt = JUDGE_PROMPT.read_text().replace("{{S}}", f"{py} {s}")
    return [
        shutil.which("claude") or "claude", "-p", prompt,
        "--model", model, "--effort", effort,
        # The judge reads untrusted chat text. It gets Bash only, may run only
        # this script's board/inbox/context commands, and nothing else is ever
        # asked for or allowed. User settings (which may bypass permissions and
        # carry hooks/plugins/MCP servers) are deliberately not loaded.
        "--permission-mode", "dontAsk", "--setting-sources", "project", "--tools", "Bash",
        "--allowedTools", f"Bash({py} {s} board *)", f"Bash({py} {s} inbox *)", f"Bash({py} {s} context *)",
        "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
        "--disable-slash-commands", "--no-session-persistence", "--output-format", "json",
    ]


def run_judge(model: str, effort: str) -> dict:
    JUDGE_CWD.mkdir(parents=True, exist_ok=True)
    with locked():
        before = set(load_state()["inbox"])
    started = now()
    used = None
    try:
        p = subprocess.run(judge_command(model, effort), cwd=JUDGE_CWD, capture_output=True, text=True,
                           timeout=900, stdin=subprocess.DEVNULL)
        try:
            out = json.loads(p.stdout)
        except Exception:
            out = {"is_error": True, "result": (p.stderr or p.stdout).strip()[-600:]}
        ok = p.returncode == 0 and not out.get("is_error")
        summary = (out.get("result") or "").strip()
        denials = [(d.get("tool_input") or {}).get("command", "")[:200] for d in out.get("permission_denials") or []]
        cost = out.get("total_cost_usd")
        used = sorted((out.get("modelUsage") or {}).keys()) or None
    except subprocess.TimeoutExpired:
        ok, summary, denials, cost = False, "judge timed out after 900s", [], None
    with locked():
        state = load_state()
        left = before & set(state["inbox"])
        for mid in left:
            state["attempts"][mid] = state["attempts"].get(mid, 0) + 1
            if state["attempts"][mid] >= MAX_ATTEMPTS:
                item = state["inbox"].pop(mid)
                state["attempts"].pop(mid, None)
                state["seen"].append(mid)
                state["dead"].append({"at": iso(now()), "message_id": mid, "chat": item.get("chat"),
                                      "from": item.get("from"), "content": (item.get("content") or "")[:200]})
        pending = len(state["inbox"])
        save_state(state)
    acked = len(before) - len(left)
    append_log(JUDGE_LOG, f"[{iso(started)}] ok={ok} model={used or model} shown={len(before)} acked={acked} "
                          f"cost={cost} secs={now() - started:.0f}\n{summary}\n"
                          + (f"DENIED (judge tried something outside its sandbox): {denials}\n" if denials else ""))
    return {"at": iso(started), "ok": ok and acked > 0, "acked": acked, "pending": pending,
            "summary": summary[:400], "denied": len(denials), "cost_usd": cost, "model_used": used}


def cmd_daemon(a) -> int:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    lock_fh = open(DAEMON_LOCK, "a+")
    try:
        fcntl.flock(lock_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("another daemon is already running")
        return 0
    lookback = parse_duration(a.since)
    write_status(pid=os.getpid(), started=iso(now()), interval=a.interval, mode="daemon", models=JUDGE_MODELS,
                 doc_comments={"state": "starting"})
    poll_fail = judge_fail = cycle = 0
    next_judge = 0.0
    doc_source = None
    while True:
        cfg = read_config()
        model = cfg["model"] or a.model
        stamp = config_stamp()
        usage, budget = usage_today(), cfg["daily_budget_usd"]
        over_budget = bool(budget) and usage["cost_usd"] >= budget
        write_status(heartbeat=now(), enabled=cfg["enabled"], model=model, models=JUDGE_MODELS, usage=usage,
                     daily_budget_usd=budget, budgets=DAILY_BUDGETS, budget_exhausted=over_budget)
        pending = 0
        if cfg["enabled"] and doc_source is None and not a.once and not a.no_docs:
            try:
                doc_source = DocCommentSource(whoami())
                doc_source.start()
            except Exception as e:
                append_log(DAEMON_LOG, f"[{iso(now())}] doc comment source not started: {e}")
        if cfg["enabled"]:
            try:
                new, pending = poll_once(lookback)
                poll_fail = 0
                if cycle % 5 == 0:   # roughly every 15 minutes
                    check_doc_visitors(whoami())
                with locked():
                    pending = len(load_state()["inbox"])   # includes doc-comment notices
                write_status(last_poll=iso(now()), last_poll_error=None, pending=pending)
                if new:
                    append_log(DAEMON_LOG, f"[{iso(now())}] poll: {new} new, {pending} pending")
            except Exception as e:
                poll_fail += 1
                write_status(last_poll_error={"at": iso(now()), "failures": poll_fail, "error": str(e)[:400]})
                append_log(DAEMON_LOG, f"[{iso(now())}] poll failed ({poll_fail}): {e}")
            if pending and not a.no_judge and not over_budget and now() >= next_judge:
                write_status(judging=True)
                result = run_judge(model, a.effort)
                usage = usage_today(add_cost=result.get("cost_usd") or 0.0)
                write_status(last_judge=result, pending=result["pending"], judging=False, heartbeat=now(), usage=usage,
                             budget_exhausted=bool(budget) and usage["cost_usd"] >= budget)
                append_log(DAEMON_LOG, f"[{iso(now())}] judge: {json.dumps(result, ensure_ascii=False)}")
                judge_fail = 0 if result["ok"] else judge_fail + 1
                try:
                    sync_heat()      # visitors the judge just added get their heat right away
                except Exception as e:
                    append_log(DAEMON_LOG, f"[{iso(now())}] heat not updated: {e}")
                next_judge = now() + (min(3600, 300 * 2 ** min(judge_fail - 1, 4)) if judge_fail else 0)
        cycle += 1
        if a.once:
            return 0
        # Sleep in short slices so a switch flipped in the app takes effect within seconds.
        deadline = now() + (a.interval if poll_fail == 0 else min(900, a.interval * 2 ** min(poll_fail, 3)))
        beat = now()
        while now() < deadline:
            time.sleep(5)
            if config_stamp() != stamp:
                next_judge = 0.0
                break
            if now() - beat >= 60:
                write_status(heartbeat=now())
                beat = now()


def cmd_config(a) -> int:
    if a.model and a.model not in {m["id"] for m in JUDGE_MODELS}:
        raise SystemExit(f"model must be one of {[m['id'] for m in JUDGE_MODELS]}")
    if a.enabled is not None or a.model or a.budget is not None:
        write_config(enabled=None if a.enabled is None else a.enabled == "on", model=a.model,
                     daily_budget_usd=a.budget)
    print(json.dumps({**read_config(), "default_model": DEFAULT_JUDGE_MODEL, "models": JUDGE_MODELS,
                      "budgets": DAILY_BUDGETS, "usage_today": usage_today()}, ensure_ascii=False))
    return 0


# ----------------------------------------------------------------------------- launchd service

def launchctl(*args: str) -> tuple[int, str]:
    p = subprocess.run(["launchctl", *args], capture_output=True, text=True)
    return p.returncode, (p.stdout + p.stderr).strip()


def cmd_service(a) -> int:
    domain = f"gui/{os.getuid()}"
    target = f"{domain}/{SERVICE_LABEL}"
    if a.action == "install":
        for tool in ("lark-cli", "claude"):
            if not shutil.which(tool):
                raise SystemExit(f"{tool} not found on PATH")
        path = os.pathsep.join(dict.fromkeys([
            str(Path(shutil.which("lark-cli")).parent), str(Path(shutil.which("claude")).parent),
            str(Path(sys.executable).parent), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]))
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        plist = {
            "Label": SERVICE_LABEL,
            # The unversioned interpreter path survives `brew upgrade python`.
            "ProgramArguments": [shutil.which("python3") or sys.executable, str(SCRIPT), "daemon", "--interval", str(a.interval),
                                 "--model", a.model, "--effort", a.effort],
            "EnvironmentVariables": {"PATH": path, "HOME": str(Path.home()), "LANG": "en_US.UTF-8"},
            "WorkingDirectory": str(STATE_DIR),
            "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 60, "ProcessType": "Background",
            "StandardOutPath": str(STATE_DIR / "launchd.log"), "StandardErrorPath": str(STATE_DIR / "launchd.log"),
        }
        if a.model != DEFAULT_JUDGE_MODEL or read_config()["model"]:
            write_config(model=a.model)
        write_config(enabled=True)
        PLIST.parent.mkdir(parents=True, exist_ok=True)
        launchctl("bootout", target)
        atomic_write(PLIST, plistlib.dumps(plist))
        rc, out = launchctl("bootstrap", domain, str(PLIST))
        print(json.dumps({"result": "installed" if rc == 0 else "bootstrap_failed", "plist": str(PLIST),
                          "model": a.model, "detail": out}, ensure_ascii=False))
        return rc
    if a.action == "uninstall":
        rc, out = launchctl("bootout", target)
        existed = PLIST.exists()
        if existed:
            PLIST.unlink()
        print(json.dumps({"result": "uninstalled" if existed or rc == 0 else "not_installed", "detail": out}))
        return 0
    rc, out = launchctl("print", target)
    try:
        status = json.loads(STATUS.read_text())
    except Exception:
        status = {}
    state_line = next((l.strip() for l in out.splitlines() if l.strip().startswith("state =")), "")
    with locked():
        state = load_state()
    print(json.dumps({"installed": PLIST.exists(), "loaded": rc == 0, "launchd": state_line,
                      "running": daemon_running(), "config": read_config(), "pending": len(state["inbox"]),
                      "status": status, "recent_actions": state["log"][-5:]}, ensure_ascii=False, indent=1))
    return 0


# ----------------------------------------------------------------------------- cli

def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    def poll_args(sp, judge: bool):
        sp.add_argument("--interval", type=int, default=180, help="seconds between polls (default 180)")
        sp.add_argument("--since", default="2h", help="lookback on first run without checkpoint (default 2h)")
        sp.add_argument("--once", action="store_true", help="single cycle then exit")
        if judge:
            sp.add_argument("--model", default=DEFAULT_JUDGE_MODEL)
            sp.add_argument("--effort", default="medium")
            sp.add_argument("--no-judge", action="store_true", help="poll only; leave the inbox for someone else")
            sp.add_argument("--no-docs", action="store_true", help="do not listen for doc-comment notices")

    w = sub.add_parser("watch", help="poll Lark for an in-session Monitor; prints LARK_INBOX lines")
    poll_args(w, False)
    w.set_defaults(fn=cmd_watch)
    d = sub.add_parser("daemon", help="resident poll + sandboxed headless judge")
    poll_args(d, True)
    d.set_defaults(fn=cmd_daemon)

    i = sub.add_parser("inbox", help="candidate messages awaiting judgement")
    isub = i.add_subparsers(dest="icmd", required=True)
    isub.add_parser("show").set_defaults(fn=cmd_inbox_show)
    ia = isub.add_parser("ack")
    ia.add_argument("batch")
    ia.set_defaults(fn=cmd_inbox_ack)

    b = sub.add_parser("board", help="read/write the 门外待办 board")
    bs = b.add_subparsers(dest="bcmd", required=True)
    bs.add_parser("list").set_defaults(fn=cmd_list)
    ad = bs.add_parser("add", help="add or update a lark todo (idempotent per id)")
    ad.add_argument("--id", required=True, help="source message_id (om_…); stored as lark-<id>")
    ad.add_argument("--text", required=True, help=r"use \n between lines")
    ad.add_argument("--created-at", help="message time (ISO / 'YYYY-MM-DD HH:MM' / epoch); default now")
    ad.add_argument("--chat-id")
    ad.add_argument("--chat")
    ad.add_argument("--sender")
    ad.add_argument("--link")
    ad.add_argument("--also", action="append", help="extra related message_id (repeatable)")
    ad.add_argument("--priority", type=priority_level, choices=list(PRIORITIES),
                    help="default p1; omit on updates to keep the level")
    ad.add_argument("--project", help="project (Claude sidebar group) name from `board list`; unknown names are ignored")
    ad.set_defaults(fn=cmd_add)
    pr = bs.add_parser("priority", help="change a lark todo's priority (manual notes are never touched)")
    pr.add_argument("--id", required=True)
    pr.add_argument("--level", required=True, type=priority_level, choices=list(PRIORITIES))
    pr.add_argument("--reason")
    pr.set_defaults(fn=cmd_priority)
    dn = bs.add_parser("done", help="remove a lark todo (manual notes are never touched)")
    dn.add_argument("--id", required=True)
    dn.add_argument("--reason")
    dn.set_defaults(fn=cmd_done)
    lg = bs.add_parser("log", help="recent adds/updates/removals")
    lg.add_argument("-n", type=int, default=20)
    lg.set_defaults(fn=cmd_log)

    c = sub.add_parser("context", help="read-only recent messages of a chat or thread")
    c.add_argument("--chat-id")
    c.add_argument("--thread")
    c.add_argument("--limit", type=int, default=10)
    c.set_defaults(fn=cmd_context)

    sv = sub.add_parser("service", help="launchd agent: install / uninstall / status")
    sv.add_argument("action", choices=["install", "uninstall", "status"])
    sv.add_argument("--interval", type=int, default=180)
    sv.add_argument("--model", default=DEFAULT_JUDGE_MODEL, choices=[m["id"] for m in JUDGE_MODELS])
    sv.add_argument("--effort", default="medium")
    sv.set_defaults(fn=cmd_service)

    cf = sub.add_parser("config", help="show or change what the daemon does (also switchable in the Dewdesk app)")
    cf.add_argument("--enabled", choices=["on", "off"])
    cf.add_argument("--model")
    cf.add_argument("--budget", type=int, choices=DAILY_BUDGETS, help="daily judge spend cap in USD; 0 = no cap")
    cf.set_defaults(fn=cmd_config)

    mu = sub.add_parser("mute", help="ignore (or --unmute) a chat_id")
    mu.add_argument("chat_id")
    mu.add_argument("--unmute", action="store_true")
    mu.set_defaults(fn=cmd_mute)

    a = p.parse_args()
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
