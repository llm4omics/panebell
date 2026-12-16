#!/usr/bin/env python3
"""Local tmux controller and event inbox. The same file runs over SSH."""
import argparse
from contextlib import closing, contextmanager
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import sqlite3
import subprocess
import sys
import time
import uuid
import tempfile

BASE = Path(os.environ.get("PANEBELL_STATE_DIR") or Path.home() / ".local/state/panebell")
CONFIG = Path(os.environ.get("PANEBELL_CONFIG") or Path.home() / ".config/panebell/config.json")
REMOTE = 'python3 "$HOME/.local/lib/panebell/panebell.py"'
SSH = ["/usr/bin/ssh", "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=8", "-o", "ServerAliveCountMax=2"]
SESSION = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_-]{0,79}")
PANE = re.compile(r"\d+:%\d+:\d+")
VIEW = "pb-view-"
TMUX_PATH_CONTROL = "#{m/r:[[:cntrl:]],#{pane_current_path}}"
TMUX_NAME_CONTROL = "#{m/r:[[:cntrl:]],#{window_name}}"
CLAUDE_EVENTS = ("SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
                 "PostToolUse", "PostToolUseFailure", "Elicitation", "ElicitationResult",
                 "Stop", "StopFailure", "SessionEnd")
DEFAULT_CLAUDE_HOOK = 'exec python3 -B "$HOME/.local/lib/panebell/panebell.py" claude-hook'
SIGNAL_STATES = ("ready", "working", "permission", "question", "done", "error", "idle", "closed")
AGENT_NAME = re.compile(r"[a-z][a-z0-9_-]{0,31}")
SIGNAL_EVENT = re.compile(r"[A-Za-z0-9_.-]{1,128}")
AGENT_TERMINAL_STATES = ("done", "error")
PROTOCOL_VERSION = 1
RECEIPT_LIMIT = 256
RECEIPT_COLUMNS = "seq,id,source,state,stamp,pane,agent,sid"


def ensure_tool_path():
    """Finder and login shells may start with only the system directories."""
    paths = (os.environ.get("PATH") or os.defpath).split(os.pathsep)
    for path in ("/opt/homebrew/bin", "/usr/local/bin"):
        if path not in paths:
            paths.append(path)
    os.environ["PATH"] = os.pathsep.join(paths)


def profile_dir():
    return Path(os.environ.get("PANEBELL_CONSOLE_PROFILE") or Path.home() / "Library/Application Support/PaneBell")


def read_settings(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        if path.is_symlink():
            raise
        return {}
    if not isinstance(data, dict):
        raise ValueError(f"{path.name} must be a JSON object")
    return data


def host(*settings):
    """An omitted destination inherits. An explicit empty string selects local tmux."""
    aliases = set()
    for data in settings:
        for key in ("sshHost", "ssh_host"):
            if key not in data:
                continue
            alias = data[key]
            if not isinstance(alias, str) or (alias and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", alias)):
                raise ValueError("sshHost must be an SSH config alias or an empty string")
            aliases.add(alias)
    if len(aliases) > 1:
        raise ValueError("Conflicting SSH destinations. Check sshHost and ssh_host in config.json and connection.json.")
    return next(iter(aliases), "")


def config():
    base = read_settings(CONFIG)
    profile = read_settings(profile_dir() / "connection.json")
    alias = host(base, profile)
    if os.environ.get("PANEBELL_EXPECTED_HOST", alias) != alias:
        raise ValueError("PaneBell destination changed. Relaunch the app before continuing.")
    return {**base, **profile, "sshHost": alias, "ssh_host": alias}


def helper_config():
    ensure_tool_path()
    return config(), profile_dir()


def remote_command(settings):
    custom = settings.get("remoteHelper")
    if custom is None:
        return REMOTE
    if not isinstance(custom, str) or not custom.startswith("/") or any(ord(c) < 32 for c in custom):
        raise ValueError("remoteHelper must be an absolute path on the SSH host")
    return "python3 " + shlex.quote(custom)


def tmux(*args, check=True):
    binary = shutil.which("tmux")
    if not binary:
        raise ValueError("Install tmux on the project host and ensure it is on PATH")
    proc = subprocess.run([binary, "-u", *args], capture_output=True, encoding="utf-8", timeout=8)
    if check and proc.returncode:
        raise ValueError(proc.stderr.strip() or "tmux command failed")
    return proc


def is_view(value):
    return value.startswith(VIEW) or "__mac" in value


def session(value):
    if not isinstance(value, str) or not SESSION.fullmatch(value) or is_view(value):
        raise ValueError("Invalid project session")
    return value


def directory(raw):
    if not isinstance(raw, str) or not raw or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid project directory")
    p = Path(raw).expanduser()
    if not p.is_absolute():
        raise ValueError("Use an absolute path or ~/directory")
    return p.resolve()


def panes():
    fields = (
        "#{session_name}\t#{window_index}\t#{pane_index}\t#{pid}:#{pane_id}:#{pane_pid}\t"
        "#{pane_dead}\t#{?"+TMUX_NAME_CONTROL+",,#{window_name}}\t#{?"+TMUX_PATH_CONTROL+",,#{pane_current_path}}"
    )
    res = tmux("list-panes", "-a", "-F", fields, check=False)
    if res.returncode:
        if "no server running" in res.stderr or "No such file or directory" in res.stderr:
            return []
        raise ValueError(res.stderr.strip())
    result = []
    for line in res.stdout.splitlines():
        row = line.split("\t", 6)
        if len(row) != 7:
            continue
        group, win, pane, key, dead, name, path = row
        if is_view(group) or not SESSION.fullmatch(group) or dead != "0" or not PANE.fullmatch(key):
            continue
        result.append(dict(session=group, key=key, name=name, path=path, target=f"{group}:{win}.{pane}"))
    return result


def private_dir():
    BASE.mkdir(mode=0o700, parents=True, exist_ok=True)


@contextmanager
def database(*, track_receipts=False):
    private_dir()
    with closing(sqlite3.connect(BASE / "events.sqlite3", timeout=5)) as db, db:
        db.row_factory = sqlite3.Row
        if track_receipts:
            db.execute("BEGIN IMMEDIATE")
            tables = {row["name"] for row in db.execute("""SELECT name FROM sqlite_master
                WHERE type='table' AND name IN ('events','agent_signals_v1','receipt_meta','receipt_log')""")}
            if tables & {"receipt_meta", "receipt_log"} and not {"events", "receipt_meta", "receipt_log"} <= tables:
                raise ValueError("Invalid receipt database schema")
        db.execute("CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, state TEXT, "
                   "name TEXT, summary TEXT, session TEXT, path TEXT, pane TEXT, stamp REAL, seen INTEGER)")
        if track_receipts:
            prepare_receipts(db, tables)
        yield db
        if track_receipts:
            db.execute("UPDATE receipt_meta SET events_dirty=0 WHERE events_dirty=1")


def receipt_id(source, *identity):
    """SHA-256 of compact ASCII JSON: ["emit", id] or ["agent_signal", agent, sid, event]."""
    return hashlib.sha256(json.dumps([source, *identity], separators=(",", ":")).encode("ascii")).hexdigest()


def receipt_pane(pane):
    key = pane.removeprefix("tmux:") if isinstance(pane, str) else ""
    return "tmux:" + key if len(key) <= 64 and key.isascii() and PANE.fullmatch(key) else ""


def valid_receipt_stamp(stamp):
    return isinstance(stamp, (int, float)) and math.isfinite(stamp) and stamp > 0


def valid_receipt_agent(agent, sid):
    return (isinstance(agent, str) and AGENT_NAME.fullmatch(agent)
            and isinstance(sid, str) and re.fullmatch(r"[0-9a-f]{32}", sid))


def append_receipt(db, source, state, stamp, pane, event, agent="", sid=""):
    identity = (event,) if source == "emit" else (agent, sid, event)
    key = receipt_id(source, *identity)
    # A zero-row SELECT preserves contiguous sequences when a producer retries.
    added = db.execute("""INSERT INTO receipt_log (id,source,state,stamp,pane,agent,sid)
        SELECT ?,?,?,?,?,?,? WHERE NOT EXISTS (SELECT 1 FROM receipt_log WHERE id=?)""",
                       (key, source, state, stamp, receipt_pane(pane), agent, sid, key))
    return added.rowcount == 1


def issued_sequence(db, table):
    row = db.execute("SELECT seq FROM sqlite_sequence WHERE name=?", (table,)).fetchone()
    seq = row["seq"] if row else 0
    if type(seq) is not int or seq < 0:
        raise ValueError("Invalid receipt sequence")
    return seq


def backfill_receipts(db, agent_seq):
    query = """SELECT 'emit' AS source, state, stamp, pane, id AS event, '' AS agent, '' AS sid
        FROM events WHERE state='complete'"""
    if agent_seq:
        signal_fields = {row["name"] for row in db.execute("PRAGMA table_info(agent_signals_v1)")}
        if {"state", "stamp", "pane", "event", "agent", "sid"} <= signal_fields:
            query += """ UNION ALL SELECT 'agent_signal', state, stamp, pane, event, agent, sid
                FROM agent_signals_v1 WHERE state IN ('done','error')"""
    for row in db.execute(query + " ORDER BY stamp,source,agent,sid,event"):
        event, stamp = row["event"], row["stamp"]
        if not isinstance(event, str) or not event or not valid_receipt_stamp(stamp):
            continue
        agent, sid = row["agent"], row["sid"]
        if row["source"] == "agent_signal" and not (
                valid_receipt_agent(agent, sid) and SIGNAL_EVENT.fullmatch(event)):
            continue
        append_receipt(db, row["source"], row["state"], stamp, row["pane"], event, agent, sid)


def prepare_receipts(db, tables):
    if "receipt_meta" not in tables:
        db.execute("""CREATE TABLE receipt_log (
            seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL, source TEXT NOT NULL,
            state TEXT NOT NULL, stamp REAL NOT NULL, pane TEXT NOT NULL, agent TEXT NOT NULL, sid TEXT NOT NULL)""")
        db.execute("""CREATE TABLE receipt_meta (
            db_epoch TEXT NOT NULL, history_complete INTEGER NOT NULL,
            events_dirty INTEGER NOT NULL, agent_seq INTEGER NOT NULL)""")
        agent_seq = issued_sequence(db, "agent_signals_v1")
        legacy = bool("agent_signals_v1" in tables or db.execute("SELECT 1 FROM events LIMIT 1").fetchone())
        db.execute("INSERT INTO receipt_meta VALUES (?,?,0,?)", (uuid.uuid4().hex, int(not legacy), agent_seq))
        if legacy:
            backfill_receipts(db, agent_seq)
        # Older binaries still write the legacy tables. Detect their terminal events
        # without copying raw IDs or text into auxiliary storage.
        db.execute("""CREATE TRIGGER receipt_legacy_complete_insert AFTER INSERT ON events
            WHEN NEW.state='complete' BEGIN UPDATE receipt_meta SET events_dirty=1; END""")
        db.execute("""CREATE TRIGGER receipt_legacy_complete_update AFTER UPDATE OF state ON events
            WHEN NEW.state='complete' AND OLD.state IS NOT 'complete'
            BEGIN UPDATE receipt_meta SET events_dirty=1; END""")
        return
    db.execute(f"SELECT {RECEIPT_COLUMNS} FROM receipt_log LIMIT 0")
    rows = db.execute("SELECT db_epoch,history_complete,events_dirty,agent_seq FROM receipt_meta LIMIT 2").fetchall()
    if len(rows) != 1:
        raise ValueError("Invalid receipt metadata")
    meta = rows[0]
    if (not isinstance(meta["db_epoch"], str) or not re.fullmatch(r"[0-9a-f]{32}", meta["db_epoch"])
            or meta["history_complete"] not in (0, 1) or meta["events_dirty"] not in (0, 1)
            or type(meta["agent_seq"]) is not int or meta["agent_seq"] < 0):
        raise ValueError("Invalid receipt metadata")
    agent_seq = issued_sequence(db, "agent_signals_v1")
    if meta["events_dirty"] or agent_seq != meta["agent_seq"]:
        # The old agent table only keeps the latest signal for each session.
        backfill_receipts(db, agent_seq)
        db.execute("UPDATE receipt_meta SET history_complete=0,agent_seq=?", (agent_seq,))


def validated_receipt(row):
    source, state, key = row["source"], row["state"], row["id"]
    pane, agent, sid = row["pane"], row["agent"], row["sid"]
    if source == "emit":
        valid_origin = state == "complete" and agent == sid == ""
    else:
        valid_origin = (source == "agent_signal" and state in AGENT_TERMINAL_STATES
                        and valid_receipt_agent(agent, sid))
    if (not valid_origin or not isinstance(key, str) or not re.fullmatch(r"[0-9a-f]{64}", key)
            or not valid_receipt_stamp(row["stamp"]) or receipt_pane(pane) != pane):
        raise ValueError("Invalid receipt row")
    return dict(row)


def receipts(req):
    after, limit = req.get("after", 0), req.get("limit", 64)
    epoch = req.get("db_epoch")
    if type(after) is not int or not 0 <= after <= 2**63 - 1:
        raise ValueError("after must be a non-negative SQLite integer")
    if type(limit) is not int or not 1 <= limit <= RECEIPT_LIMIT:
        raise ValueError(f"limit must be an integer from 1 to {RECEIPT_LIMIT}")
    if "db_epoch" in req and (not isinstance(epoch, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", epoch)):
        raise ValueError("Invalid db_epoch")
    with database(track_receipts=True) as db:
        meta = db.execute("SELECT db_epoch,history_complete FROM receipt_meta").fetchone()
        result = dict(protocol_version=PROTOCOL_VERSION, db_epoch=meta["db_epoch"],
                      history_complete=bool(meta["history_complete"]), receipts=[], next_after=0,
                      has_more=False, reset_required=True)
        if epoch is not None and epoch != meta["db_epoch"]:
            return dict(result, reset_reason="epoch_changed")
        high = issued_sequence(db, "receipt_log")
        if after > high:
            return dict(result, reset_reason="cursor_ahead")
        if after and not db.execute("SELECT 1 FROM receipt_log WHERE seq=?", (after,)).fetchone():
            return dict(result, reset_reason="sequence_gap", history_complete=False)
        rows = db.execute(f"SELECT {RECEIPT_COLUMNS} FROM receipt_log WHERE seq>? ORDER BY seq LIMIT ?",
                          (after, limit + 1)).fetchall()
        last = rows[-1]["seq"] if rows else after
        if (any(row["seq"] != after + offset for offset, row in enumerate(rows, 1))
                or (len(rows) <= limit and last != high)):
            return dict(result, reset_reason="sequence_gap", history_complete=False)
        page = [validated_receipt(row) for row in rows[:limit]]
        return dict(result, receipts=page, next_after=page[-1]["seq"] if page else after,
                    has_more=len(rows) > limit, reset_required=False)


def _continued_turns(sid, turns, deadline):
    """Find a user message after an exact completed turn. Return timestamps only."""
    from datetime import datetime
    root = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser().resolve()
    dbfile = root / "state_5.sqlite"
    folder = root / "sessions"
    if (not dbfile.is_file() or dbfile.is_symlink() or folder.is_symlink()
            or str(uuid.UUID(sid)) != sid):
        return {}
    with closing(sqlite3.connect(dbfile.as_uri() + "?mode=ro", uri=True, timeout=0.08)) as db:
        rows = db.execute("SELECT rollout_path FROM threads WHERE id=? LIMIT 2", (sid,)).fetchall()
    if len(rows) != 1 or not isinstance(rows[0][0], str):
        return {}
    path = Path(rows[0][0])
    if (not path.is_absolute() or path.is_symlink() or not path.resolve().is_relative_to(folder)
            or path.suffix != ".jsonl" or not path.is_file()):
        return {}
    # A very long or truncated log can leave an old event unconfirmed. Never
    # treat missing evidence or a later completion as an explicit user input.
    with path.open("rb") as stream:
        offset = max(0, stream.seek(0, 2) - 4 * 1024 * 1024)
        stream.seek(offset)
        lines = stream.read(4 * 1024 * 1024).split(b"\n")
    if offset:
        lines = lines[1:]
    proof = {}
    later = None
    now = time.time()
    for line in reversed(lines):
        if time.monotonic() >= deadline:
            break
        if b'"user_message"' not in line and b'"task_complete"' not in line:
            continue
        event = json.loads(line)
        if not isinstance(event, dict) or event.get("type") != "event_msg":
            continue
        data = event.get("payload")
        if not isinstance(data, dict) or data.get("type") not in ("user_message", "task_complete"):
            continue
        stamp = event.get("timestamp")
        if not isinstance(stamp, str):
            return {}
        date = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        if date.tzinfo is None:
            return {}
        at = date.timestamp()
        if data["type"] == "user_message":
            message = data.get("message", data.get("text"))
            later = at if at <= now and isinstance(message, str) and message.strip() else None
        elif data.get("turn_id") in turns and later and 0 < at < later:
            turn = data["turn_id"]
            key, completed = turns[turn]
            if completed < later:
                proof[key] = later
            later = None
        else:
            # Never associate one message with several earlier completed turns.
            later = None
    return proof


def _has_thread_writer(path, pid, deadline):
    """Verify a writer by file identity. Do not read lock contents or other files."""
    if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
        return False
    identity = path.stat()
    if identity.st_uid != os.geteuid() or identity.st_nlink != 1:
        return False
    if sys.platform.startswith("linux"):
        base = Path("/proc") / str(pid)
        for n, descriptor in enumerate((base / "fd").iterdir()):
            if n >= 2048 or time.monotonic() >= deadline:
                return False
            try:
                if not os.path.samestat(descriptor.stat(), identity):
                    continue
                meta = (base / "fdinfo" / descriptor.name).read_text()
                if any(re.match(r"lock:\s+\d+:\s+(FLOCK|POSIX|OFDLCK)\s+ADVISORY\s+WRITE\s", line)
                       for line in meta.splitlines()):
                    return os.path.samestat(descriptor.stat(), identity) and os.path.samestat(path.stat(), identity)
            except (OSError, UnicodeError):
                continue
    elif sys.platform == "darwin":
        # Darwin lsof may leave the lock column blank even for flock(LOCK_EX).
        # Verify the sole opener and a conflicting, nonblocking shared lock.
        remaining = min(0.45, deadline - time.monotonic())
        if remaining <= 0:
            return False
        proc = subprocess.run(["/usr/sbin/lsof", "-nP", "-Fpf", str(path)], capture_output=True,
                              text=True, timeout=remaining)
        if proc.returncode or {s for s in proc.stdout.splitlines() if s.startswith("p")} != {"p" + str(pid)}:
            return False
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            if not os.path.samestat(os.fstat(stream.fileno()), identity):
                return False
            try:
                fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return os.path.samestat(path.stat(), identity)
            fcntl.flock(stream, fcntl.LOCK_UN)
    return False


def _turn_writer(sid, pane, sample, deadline):
    """Bind the thread to the original pane's foreground process group."""
    processes, children = sample
    if not processes or not receipt_pane(pane):
        return None
    obs = foreground_observation(int(pane.rsplit(":", 1)[1]), processes, children)
    if not obs:
        return None
    _, leader, fg, members = obs
    if fg[4] != "codex":
        return None
    root = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser().resolve()
    lock = root / "thread-writer-locks" / (sid + ".lock")
    for pid, row in members:
        if (row[1] == leader and row[2] == leader and row[4] == "codex"
                and _has_thread_writer(lock, pid, deadline)):
            return dict(fg_pid=leader, fg_lstart=fg[3])
    return None


def receipt_activity(req):
    """Read-only v1 evidence for a bounded set of known opaque receipt IDs."""
    keys = req.get("ids")
    if (set(req) != {"action", "protocol_version", "ids"} or not isinstance(keys, list)
            or not 1 <= len(keys) <= RECEIPT_LIMIT
            or any(not isinstance(k, str) or not re.fullmatch("[0-9a-f]{64}", k) for k in keys)
            or len(keys) != len(set(keys))):
        raise ValueError("Invalid receipt activity request")
    dbfile = BASE / "events.sqlite3"
    if not dbfile.is_file():
        return dict(continued=[], status="unavailable")
    deadline = time.monotonic() + 0.65
    marks = ",".join("?" for _ in keys)
    proof, sessions = {}, {}
    status = "ok"
    with closing(sqlite3.connect(dbfile.absolute().as_uri() + "?mode=ro", uri=True, timeout=0.12)) as db:
        db.row_factory = sqlite3.Row
        db.execute("BEGIN")
        events = {r["id"]: validated_receipt(r) for r in db.execute(
            f"SELECT {RECEIPT_COLUMNS} FROM receipt_log WHERE id IN ({marks})", keys) if r["pane"]}
        if db.execute("SELECT 1 FROM sqlite_master WHERE name='receipt_continuations'").fetchone():
            for item in db.execute(f"SELECT id,stamp FROM receipt_continuations WHERE id IN ({marks})", keys):
                row = events.get(item["id"])
                if row and row["source"] == "agent_signal" and row["state"] == "done":
                    proof[item["id"]] = item["stamp"]
        wanted = {k for k, v in events.items() if v["source"] == "emit"}
        if wanted:
            for row in db.execute("""SELECT id,stamp,pane FROM events WHERE state='complete'
                                    AND id LIKE 'codex:%' ORDER BY rowid DESC"""):
                if time.monotonic() >= deadline:
                    status = "partial"
                    break
                key = receipt_id("emit", row["id"])
                if key not in wanted:
                    continue
                wanted.remove(key)
                match = re.fullmatch(r"codex:([0-9a-f-]{36}):([a-zA-Z0-9._-]{1,160})", row["id"])
                if (match and receipt_pane(row["pane"]) == events[key]["pane"]
                        and row["stamp"] == events[key]["stamp"]):
                    sessions.setdefault(match[1], {})[match[2]] = (key, row["stamp"])
                if not wanted:
                    break
    writers = {}
    sample = None
    for sid, turns in sessions.items():
        if time.monotonic() >= deadline:
            status = "partial"
            break
        try:
            matches = _continued_turns(sid, turns, deadline)
            proof.update(matches)
            if matches and sample is None:
                sample = process_sample()
            for key in matches:
                writer = _turn_writer(sid, events[key]["pane"], sample, deadline)
                if writer:
                    writers[key] = writer
        except (OSError, ValueError, RecursionError, OverflowError, TypeError, sqlite3.Error,
                subprocess.SubprocessError):
            status = "partial"
    result = []
    for key, at in proof.items():
        row = events[key]
        if type(at) in (int, float) and row["stamp"] < at <= time.time():
            result.append(dict(id=key, pane=row["pane"], stamp=row["stamp"],
                               agent=row["agent"] or "codex", continued_at=at))
            if key in writers:
                result[-1]["writer"] = writers[key]
    return dict(continued=result, status=status)


def emit(req):
    key, state = req["id"], req["state"]
    if not isinstance(key, str) or not key.strip() or len(key) > 256 or state not in ("waiting", "complete", "clear"):
        raise ValueError("Use a stable run ID and a valid state")
    fields = [req.get(k, "") for k in ("name", "summary", "session", "path", "pane")]
    name, summary, group, path, pane = fields
    if not all(isinstance(v, str) for v in fields) or len(name) > 200 or len(summary) > 4000:
        raise ValueError("Invalid event text")
    if group:
        session(group)
    if path:
        path = str(directory(path))
    if pane and not PANE.fullmatch(pane):
        raise ValueError("Invalid pane identity")
    with database(track_receipts=True) as db:
        stamp = time.time()
        changed = db.execute("""INSERT INTO events VALUES (?,?,?,?,?,?,?,?,0)
            ON CONFLICT(id) DO UPDATE SET state=excluded.state,name=excluded.name,
            summary=excluded.summary,session=excluded.session,path=excluded.path,pane=excluded.pane,
            stamp=excluded.stamp,seen=0
            WHERE events.state != 'complete' AND events.state != excluded.state
            AND (excluded.state = 'complete' OR events.state = 'waiting')""",
                   (key, state, name or key, summary, group, path, pane, stamp))
        if state == "complete" and changed.rowcount:
            append_receipt(db, "emit", state, stamp, pane, key)
    return {}


def inbox():
    with database() as db:
        return [dict(r) for r in db.execute("SELECT * FROM events WHERE state != 'clear' AND seen=0 ORDER BY stamp DESC")]


def current_location():
    if not os.environ.get("TMUX_PANE"):
        return {}
    pane_id = os.environ["TMUX_PANE"]
    if not re.fullmatch(r"%\d+", pane_id):
        return {}
    row = next((p for p in panes() if p["key"].split(":")[1] == pane_id), None)
    return {"session": row["session"], "path": row["path"], "pane": row["key"]} if row else {}


def install_pi(dry_run=False):
    """Opt in only. Follow the installed application path across atomic release switches."""
    source = Path(__file__).absolute().parent / "host/panebell-pi.js"
    if not source.is_file():
        raise ValueError("Install the PaneBell host files before enabling Pi")
    base = Path(os.environ.get("PI_CODING_AGENT_DIR") or Path.home() / ".pi/agent").expanduser()
    target = base / "extensions/panebell-pi.js"
    if target.is_symlink() and target.readlink() == source:
        return {"path": str(target), "changed": False}
    if target.is_symlink() or target.exists():
        raise ValueError(f"Refusing to replace a different Pi extension at {target}")
    if not dry_run:
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        target.symlink_to(source)
    return {"path": str(target), "changed": True, "dry_run": dry_run}


def install_opencode(legacy=False, dry_run=False):
    """Install exactly one version of the optional event plugin."""
    name = "panebell-opencode-v1.js" if legacy else "panebell-opencode.js"
    source = Path(__file__).absolute().parent / "host" / name
    if not source.is_file() or not source.with_name("panebell-opencode.js").is_file():
        raise ValueError("Install the PaneBell host files first")
    xdg = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    base = Path(os.environ.get("OPENCODE_CONFIG_DIR") or xdg / "opencode").expanduser()
    target = base / "plugins/panebell.js"
    linked = target.is_symlink() and target.readlink() == source
    if not linked and (target.is_symlink() or target.exists()):
        raise ValueError(f"Refusing to replace another OpenCode plugin at {target}")
    report = enable_apps(["opencode"], dry_run)
    if not linked and not dry_run:
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        target.symlink_to(source)
    return dict(path=str(target), changed=not linked or bool(report["added"]), dry_run=dry_run, legacy=legacy)


def enable_apps(agents, dry_run=False):
    """Register an activation time once, so existing histories never flood the inbox."""
    if not (Path(__file__).absolute().parent / "host/app-activity.cjs").is_file():
        raise ValueError("Install the PaneBell host files first")
    path = BASE / "app-sources.json"
    if path.is_symlink():
        raise ValueError("Refusing to replace symlinked app sources")
    config = json.loads(path.read_text()) if path.exists() else {}
    if not isinstance(config, dict):
        raise ValueError("Invalid app sources configuration")
    added = sorted(set(agents) - set(config))
    if added and not dry_run:
        private_dir()
        config.update(dict.fromkeys(added, time.time()))
        atomic_write_text(path, json.dumps(config, sort_keys=True) + "\n")
    return dict(path=str(path), added=added, dry_run=dry_run)


def app_activity():
    script = Path(__file__).absolute().parent / "host/app-activity.cjs"
    if not (BASE / "app-sources.json").is_file() or not script.is_file():
        return None
    candidates = [Path.home() / ".local/bin/node", Path("/opt/homebrew/bin/node"),
                  Path("/usr/local/bin/node"), Path(shutil.which("node") or "/usr/bin/node")]
    node = next((str(p) for p in candidates if p.is_absolute() and p.is_file() and os.access(p, os.X_OK)), None)
    if not node:
        return None
    try:
        result = subprocess.run([node, "--no-warnings", str(script)], capture_output=True,
                                timeout=3, check=True, env={**os.environ, "PANEBELL_STATE_DIR": str(BASE)})
        return json.loads(result.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def _claude_transition(db, sid, owner, state, token, hook):
    """Match overlapping Claude dialogs across hooks with different identifier sets."""
    db.execute("""CREATE TABLE IF NOT EXISTS claude_dialogs_v1 (
        sid TEXT, owner INTEGER, kind TEXT, tool TEXT, call TEXT, args TEXT, token TEXT PRIMARY KEY)""")
    action = hook["hook_event_name"]
    if action in ("SessionStart", "UserPromptSubmit", "Stop", "StopFailure", "SessionEnd"):
        db.execute("DELETE FROM claude_dialogs_v1 WHERE sid=? AND owner=?", (sid, owner))
        return state, token

    def digest(value):
        return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()[:32]

    mcp = action in ("Elicitation", "ElicitationResult")
    call = hook.get("elicitation_id" if mcp else "tool_use_id")
    call = digest(call) if call else ""
    tool = digest([hook.get("prompt_id"), "mcp" if mcp else "tool",
                   hook.get("mcp_server_name" if mcp else "tool_name")])
    args = digest(None if mcp else hook.get("tool_input"))
    same = db.execute("SELECT * FROM claude_dialogs_v1 WHERE sid=? AND owner=? AND tool=? ORDER BY rowid",
                      (sid, owner, tool)).fetchall()
    # PermissionRequest often lacks a call ID. PostToolUse may include edited input.
    match = next((r for r in same if call and call == r["call"]), None)
    if not match:
        match = next((r for r in same if (not call or not r["call"]) and args == r["args"]), None)
    if state == "working":
        if not match and len(same) == 1 and not same[0]["call"]:
            match = same[0]
        if not match:
            return None
        db.execute("DELETE FROM claude_dialogs_v1 WHERE token=?", (match["token"],))
    elif not match:
        db.execute("INSERT INTO claude_dialogs_v1 VALUES (?,?,?,?,?,?,?)",
                   (sid, owner, state, tool, call, args, token))
    elif call and not match["call"]:
        db.execute("UPDATE claude_dialogs_v1 SET call=? WHERE token=?", (call, match["token"]))
    # A single pane only shows one active badge. Promote the next unresolved dialog on resolution.
    first = db.execute("SELECT kind,token FROM claude_dialogs_v1 WHERE sid=? AND owner=? ORDER BY rowid LIMIT 1",
                       (sid, owner)).fetchone()
    return (first["kind"], first["token"]) if first else (state, token)


def valid_hook_id(value):
    return isinstance(value, str) and 0 < len(value) <= 256 and value.isprintable() and bool(value.strip())


def active_hook_turn(db, agent, sid):
    db.execute("""CREATE TABLE IF NOT EXISTS hook_turns_v1 (
        seq INTEGER PRIMARY KEY, agent TEXT, sid TEXT, turn TEXT, owner INTEGER, steps INTEGER,
        identified INTEGER, UNIQUE(agent,sid,turn))""")
    return db.execute("SELECT * FROM hook_turns_v1 WHERE agent=? AND sid=? ORDER BY seq DESC LIMIT 1",
                      (agent, sid)).fetchone()


def start_hook_turn(db, agent, sid, owner, turn, *, steps=None, identified=False):
    row = db.execute("""INSERT INTO hook_turns_v1 (agent,sid,turn,owner,steps,identified)
        VALUES (?,?,?,?,?,?) ON CONFLICT(agent,sid,turn) DO NOTHING""",
                     (agent, sid, turn, owner, steps, identified))
    return "start-" + turn if row.rowcount else None


def claude_turn(db, sid, owner, token, hook, old):
    action = hook["hook_event_name"]
    if action not in ("UserPromptSubmit", "Stop", "StopFailure"):
        return token
    prompt = hook.get("prompt_id")
    turn = receipt_id("claude_prompt", prompt) if prompt else None
    active = active_hook_turn(db, "claude", sid)
    if action == "UserPromptSubmit":
        return start_hook_turn(db, "claude", sid, owner, turn or token, identified=bool(turn))
    if old and (old["owner"] not in (0, owner) or (not turn and old["state"] in ("permission", "question"))):
        return None
    if turn and (not active or active["turn"] != turn):
        return None
    if not active:
        return token  # Older versions can send Stop without a prior UserPromptSubmit hook.
    return "turn-" + active["turn"] if active["owner"] == owner else None


def agy_turn(db, sid, owner, token, hook, old):
    kind, turn, steps = hook
    if kind == "SessionStart":
        return None if old and old["owner"] == owner else token
    active = active_hook_turn(db, "agy", sid)
    if kind == "PreInvocation":
        if active and steps <= active["steps"]:
            return None
        return start_hook_turn(db, "agy", sid, owner, turn or receipt_id("agy_steps", steps),
                               steps=steps, identified=bool(turn))
    if not active or active["owner"] != owner or not old or old["owner"] != owner:
        return None
    if (turn or active["identified"]) and turn != active["turn"]:
        return None
    # The native Stop envelope has no turn ID. This pair assumes in-order delivery.
    return "turn-" + active["turn"]


def agent_signal(agent, session_id, state, event, *, owner=None, claude=None, agy=None, pane_key=None):
    """Keep the latest explicit state per agent session. Never collect prompt text."""
    if (not AGENT_NAME.fullmatch(agent) or state not in SIGNAL_STATES
            or not SIGNAL_EVENT.fullmatch(event) or not 0 < len(session_id) <= 256):
        raise ValueError("Invalid agent signal")
    sid = hashlib.sha256(session_id.encode()).hexdigest()[:32]
    if owner is None:
        owner = os.getppid()
    key = current_location().get("pane") if pane_key is None else pane_key
    if not key and state != "closed":
        return
    pane = "tmux:" + key if key else ""
    with database(track_receipts=True) as db:
        db.execute("""CREATE TABLE IF NOT EXISTS agent_signals_v1 (
            seq INTEGER PRIMARY KEY AUTOINCREMENT, agent TEXT, sid TEXT, state TEXT,
            event TEXT, pane TEXT, stamp REAL, owner INTEGER, UNIQUE(agent,sid))""")
        old = db.execute("SELECT * FROM agent_signals_v1 WHERE agent=? AND sid=?", (agent, sid)).fetchone()
        if claude is not None:
            event = claude_turn(db, sid, owner, event, claude, old)
            if event is None:
                return
            transition = _claude_transition(db, sid, owner, state, event, claude)
            if not transition:
                return
            state, event = transition
        if agy is not None:
            event = agy_turn(db, sid, owner, event, agy, old)
            if event is None:
                return
        if old and old["event"] == event and old["owner"] == owner:
            return
        if claude is not None and state in AGENT_TERMINAL_STATES and old and old["state"] in AGENT_TERMINAL_STATES:
            return
        stamp = time.time()
        if state in AGENT_TERMINAL_STATES and not append_receipt(db, "agent_signal", state, stamp, pane, event, agent, sid):
            return
        # Preserve evidence of a new, explicit turn even when it finishes
        # between client polls. Generic observed activity cannot create this row.
        prompted = ((claude is not None and claude.get("hook_event_name") == "UserPromptSubmit")
                    or (agy is not None and agy[0] == "PreInvocation")
                    or (claude is None and agy is None and agent not in ("claude", "agy")))
        if (prompted and state == "working" and old and old["state"] == "done" and pane
                and old["owner"] == owner and old["pane"] == pane and stamp > old["stamp"]):
            previous_id = receipt_id("agent_signal", agent, sid, old["event"])
            db.execute("CREATE TABLE IF NOT EXISTS receipt_continuations (id TEXT PRIMARY KEY, stamp REAL NOT NULL)")
            db.execute("INSERT OR IGNORE INTO receipt_continuations VALUES (?,?)", (previous_id, stamp))
        if state == "closed":
            if not old or old["owner"] != owner:
                return
            # A closed terminal must not discard a completion the Mac has not yet seen.
            if old["state"] in AGENT_TERMINAL_STATES:
                state, event, stamp = old["state"], old["event"], old["stamp"]
            pane, owner = "", 0
        else:
            if state == "ready" and old and old["state"] in AGENT_TERMINAL_STATES:
                # Loading the extension again is not evidence of a new user turn.
                state, event, stamp = old["state"], old["event"], old["stamp"]
            # Reusing the same shell for a different session invalidates old jump targets.
            db.execute("UPDATE agent_signals_v1 SET pane='', owner=0 WHERE pane=? AND (agent!=? OR sid!=?)",
                       (pane, agent, sid))
        saved = db.execute("""INSERT OR REPLACE INTO agent_signals_v1
                   (agent,sid,state,event,pane,stamp,owner) VALUES (?,?,?,?,?,?,?)""",
                   (agent, sid, state, event, pane, stamp, owner))
        db.execute("UPDATE receipt_meta SET agent_seq=?", (saved.lastrowid,))


def agent_signals():
    """Bounded snapshot shared with dashboard readers. Unavailable is distinct from empty."""
    path = BASE / "events.sqlite3"
    if not path.is_file():
        return []
    try:
        with closing(sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True, timeout=0.2)) as db:
            db.row_factory = sqlite3.Row
            if not db.execute("SELECT 1 FROM sqlite_master WHERE name='agent_signals_v1'").fetchone():
                return []
            rows = db.execute("""SELECT seq,agent,sid,state,event,pane,stamp,owner FROM agent_signals_v1
                                 ORDER BY seq DESC LIMIT 128""").fetchall()
    except sqlite3.Error:
        return None  # A busy or incompatible optional table must not break other terminals.
    result = []
    for row in rows:
        item = dict(row)
        owner = item.pop("owner")
        if isinstance(owner, int) and owner > 1:
            try:
                os.kill(owner, 0)
            except (OSError, OverflowError):
                item["pane"] = ""
        else:
            item["pane"] = ""
        result.append(item)
    return result


def claude_owner():
    """Follow a hook shell to the interactive CLI. A hook process exits after every event."""
    if not os.environ.get("TMUX") or not os.environ.get("TMUX_PANE"):
        return None
    pid = os.getppid()
    for _ in range(5):
        if pid <= 1:
            break
        try:
            proc = Path("/proc") / str(pid)
            if proc.is_dir():
                args = (proc / "cmdline").read_bytes().decode(errors="replace").strip("\0").split("\0")
                ppid = int((proc / "stat").read_text().rsplit(") ", 1)[1].split()[1])
                comm = (proc / "comm").read_text().strip()
            else:
                line = subprocess.check_output(["ps", "-p", str(pid), "-o", "ppid=,command="],
                                               timeout=1, text=True).strip()
                parent, *args = line.split()
                ppid, comm = int(parent), Path(args[0]).name
            name = Path(args[0]).name
            if (name == "claude" or comm == "claude" or "/claude/versions/" in args[0]
                    or (name in ("node", "bun") and len(args) > 1 and "/claude-code/" in args[1])):
                if any(a in ("-p", "--print", "--sdk-url", "--output-format") or
                       a.startswith(("--sdk-url=", "--output-format=")) for a in args):
                    return None
                return pid
            if name not in ("sh", "bash", "zsh", "dash", "fish", "env"):
                break
            pid = ppid
        except (OSError, ValueError, IndexError, subprocess.SubprocessError):
            break
    return None


def claude_hook(event):
    """Observe the main CLI without responding to permission requests."""
    if not isinstance(event, dict):
        return
    kind, sid = event.get("hook_event_name"), event.get("session_id")
    if not valid_hook_id(sid) or kind not in CLAUDE_EVENTS or event.get("agent_id"):
        return
    if event.get("prompt_id") not in (None, "") and not valid_hook_id(event["prompt_id"]):
        return
    owner = claude_owner()
    if owner:
        state = {"SessionStart": "ready", "UserPromptSubmit": "working", "PermissionRequest": "permission",
                 "PostToolUse": "working", "PostToolUseFailure": "working", "PreToolUse": "question",
                 "Elicitation": "question", "ElicitationResult": "working", "Stop": "done",
                 "StopFailure": "error", "SessionEnd": "closed"}[kind]
        if kind == "PreToolUse" and event.get("tool_name") != "AskUserQuestion":
            return
        if kind == "PermissionRequest" and event.get("tool_name") == "AskUserQuestion":
            state = "question"
        if kind == "SessionStart" and event.get("source") == "compact":
            return
        agent_signal("claude", sid, state, uuid.uuid4().hex, owner=owner, claude=event)
        return
    # Older standalone installations can forward approval events outside the CLI.
    if os.environ.get("TMUX") and os.environ.get("TMUX_PANE"):
        return
    if not isinstance(sid, str) or not sid or kind not in (
            "PermissionRequest", "PostToolUse", "PostToolUseFailure", "Stop", "SessionEnd"):
        return
    if kind != "PermissionRequest" and not (BASE / "events.sqlite3").exists():
        return
    location = current_location() if kind == "PermissionRequest" else {}
    if kind == "PermissionRequest" and not location:
        return
    signature = hashlib.sha256(json.dumps([event.get("tool_name"), event.get("tool_input")],
                                          sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("CREATE TABLE IF NOT EXISTS permission_waits (sid TEXT, signature TEXT, event TEXT, "
                   "PRIMARY KEY (sid,signature))")
        if kind == "PermissionRequest":
            receipt = "permission:" + uuid.uuid4().hex
            added = db.execute("INSERT OR IGNORE INTO permission_waits VALUES (?,?,?)", (sid, signature, receipt))
            if added.rowcount:
                tool = str(event.get("tool_name") or "tool")[:120]
                db.execute("INSERT INTO events VALUES (?,?,?,?,?,?,?,?,0)",
                           (receipt, "waiting", Path(location["path"]).name or "Claude Code",
                            "Claude Code requests permission to use " + tool + ".", location["session"],
                            location["path"], location["pane"], time.time()))
        else:
            where, values = ("sid=?", (sid,)) if kind in ("Stop", "SessionEnd") else ("sid=? AND signature=?", (sid,signature))
            db.execute("UPDATE events SET state='clear' WHERE id IN (SELECT event FROM permission_waits WHERE "+where+")",
                       values)
            db.execute("DELETE FROM permission_waits WHERE "+where, values)


def process_image(pid):
    """Read the process executable from the kernel, independently of argv and comm."""
    try:
        if sys.platform.startswith("linux"):
            return (Path("/proc") / str(pid) / "exe").resolve(strict=True)
        if sys.platform == "darwin":
            import ctypes
            libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
            buffer = ctypes.create_string_buffer(4096)
            if libproc.proc_pidpath(pid, buffer, len(buffer)) > 0:
                return Path(os.fsdecode(buffer.value)).resolve(strict=True)
    except OSError:
        pass
    return None


def agy_owner(key):
    session_env = os.environ.get("TMUX", "").rsplit(",", 2)
    binding = re.fullmatch(r"([0-9]+):(%[0-9]+):([0-9]+)", key or "")
    if (not binding or len(session_env) != 3 or not session_env[0].startswith("/")
            or session_env[1] != binding[1] or not re.fullmatch(r"[0-9]+", session_env[2])
            or os.environ.get("TMUX_PANE") != binding[2]):
        return None
    installed = shutil.which("agy")
    if not installed:
        return None
    executable = Path(installed).resolve()
    processes, children = process_sample()
    if not processes:
        return None
    pane = foreground_observation(int(binding[3]), processes, children)
    if pane is None:
        return None
    members = dict(pane[3])
    pid = os.getppid()
    for _ in range(8):
        proc = members.get(pid)
        if proc is None or proc[1] != pane[1] or proc[2] != pane[1]:
            break
        if process_image(pid) == executable:
            return pid
        if proc[4].removeprefix("-") not in SHELL_COMMANDS | {"env"}:
            break
        pid = proc[0]
    return None


def agy_hook(event):
    """Observe linked Antigravity CLI lifecycle events without controlling execution."""
    if not isinstance(event, dict):
        return {"decision": ""}
    kind, sid = event.get("hookEventName"), event.get("conversationId")
    response = {"decision": ""} if kind == "Stop" else {}
    if not valid_hook_id(sid) or kind not in ("SessionStart", "PreInvocation", "Stop"):
        return response
    identifier = event.get("turnId", event.get("promptId"))
    if identifier is not None and not valid_hook_id(identifier):
        return response
    token = receipt_id("agy_turn", identifier) if identifier else None
    steps = None
    if kind == "PreInvocation":
        steps, invocation = event.get("initialNumSteps"), event.get("invocationNum")
        if type(steps) is not int or not 0 <= steps < 2**63 or type(invocation) is not int or invocation != 0:
            return response
        state = "working"
    elif kind == "Stop":
        execution = event.get("executionNum")
        if (event.get("fullyIdle") is not True or type(execution) is not int or not 0 <= execution < 2**63
                or event.get("continuationActive", execution > 0) is not (execution > 0)):
            return response
        reason = event.get("terminationReason")
        if reason not in ("NO_TOOL_CALL", "ERROR"):
            return response
        state = "error" if reason == "ERROR" else "done"
    else:
        state = "ready"
    if not os.environ.get("TMUX") or not os.environ.get("TMUX_PANE"):
        # Keep lookup inert outside a configured hook subprocess.
        return response
    key = current_location().get("pane")
    owner = agy_owner(key)
    if owner:
        agent_signal("agy", sid, state, uuid.uuid4().hex, owner=owner, agy=(kind, token, steps), pane_key=key)
    return response


# A pane-local tag keeps two shells in the same directory distinguishable.
# Only a bounded hexadecimal value may cross a tab-separated format boundary.
OPEN_TAG = "#{?#{m/r:^[0-9a-f]+$,#{@pb_open_id}},#{@pb_open_id},}"
OPEN_NAME = re.compile(r"[\w .+(),\[\]=\-]{1,80}")


def _confirm_open_pane(group, key, root, *, name=None, created=True, recipe_path=None):
    # tmux may return the server cwd (or no cwd) before the child runs chdir.
    # Retry only that child's live path, never creation or the choice of pane.
    delays = (0, .01, .02, .04, .08, .15, .25, .45) if created and recipe_path is None else (0,)
    for delay in delays:
        if delay:
            time.sleep(delay)
        row = next((p for p in panes() if p["session"] == group and p["key"] == key), None)
        if not row:
            raise ValueError("The new shell closed before it could be attached")
        if name is not None and row["name"] != name:
            raise ValueError("Window identity or directory changed")
        # A recipe may intentionally change directories once it starts.
        path = recipe_path if recipe_path is not None else row["path"]
        if path and directory(path) == root:
            return row
    raise ValueError("The new window did not start in the requested directory")


def open_window(req, group, root):
    token = req.get("window_token")
    name = req.get("window_name")
    if (req.get("protocol_version") != PROTOCOL_VERSION or not isinstance(token, str)
            or not re.fullmatch(r"[0-9a-f]{32}", token) or not isinstance(name, str)
            or not OPEN_NAME.fullmatch(name) or name != name.strip()
            or "choice" in req or "exact" in req or "__mac" in group):
        raise ValueError("Invalid named window request")
    view = view_name(req["client"], group)
    if not root.is_dir():
        raise ValueError("Project directory does not exist on this host")
    # A retry with the same token must never select another same-name window.
    fields = "#{session_name}\t#{pid}:#{pane_id}:#{pane_pid}\t" + OPEN_TAG
    listing = tmux("list-panes", "-a", "-F", fields, check=False)
    if listing.returncode and not any(text in listing.stderr for text in ("no server running", "No such file or directory")):
        raise ValueError("Unable to verify existing windows")
    keys = set()
    for line in listing.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) == 3 and parts[2] == token:
            keys.add(parts[1])
    if len(keys) > 1:
        raise ValueError("Ambiguous window token")
    if keys:
        key = next(iter(keys))
    else:
        exists = tmux("has-session", "-t", "=" + group, check=False).returncode == 0
        cmd = ["new-window", "-t", "=" + group + ":"] if exists else ["new-session", "-s", group]
        # A named window requests a normal interactive shell, never a recipe.
        created = tmux(*cmd, "-d", "-n", name, "-P", "-F", "#{pid}:#{pane_id}:#{pane_pid}",
                       "-c", str(root).replace("#", "##"))
        key = created.stdout.strip()
        if not PANE.fullmatch(key):
            raise ValueError("Unable to confirm the new window")
        target = key.split(":")[1]
        condition = "#{==:#{pid}:#{pane_id}:#{pane_pid}," + key + "}"
        result = tmux("if-shell", "-F", "-t", target, condition,
                      shlex.join(["set-option", "-p", "-t", target, "@pb_open_id", token]),
                      "display-message -p changed")
        if result.stdout.strip():
            raise ValueError("The new pane changed before confirmation")
    row = _confirm_open_pane(group, key, root, name=name, created=not keys)
    return {"pane": row, "view": view}


def open_project(req):
    group, root = session(req["session"]), directory(req["path"])
    selected, exact = req.get("choice"), req.get("exact")
    private_dir()
    with (BASE / "open.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if "window_token" in req or "window_name" in req:
            return open_window(req, group, root)
        live = [p for p in panes() if p["session"] == group]
        if exact:
            matches = [p for p in live if p["key"] == exact]
        else:
            matches = [p for p in live if p["path"] and Path(p["path"]).resolve().is_relative_to(root)]
            if selected:
                matches = [p for p in matches if p["key"] == selected]
        if len(matches) > 1:
            return {"choices": matches}
        if matches:
            row = matches[0]
        elif selected or exact:
            raise ValueError("That pane closed or changed projects. Open the project again.")
        elif any(not p["path"] for p in live):
            raise ValueError("Could not verify all project pane directories")
        else:
            if not root.is_dir():
                raise ValueError("Project directory does not exist on this host")
            exists = tmux("has-session", "-t", "="+group, check=False).returncode == 0
            cmd = ["new-window", "-t", "="+group+":"] if exists else ["new-session", "-s", group]
            launch = ["-d", "-P", "-F", "#{pid}:#{pane_id}:#{pane_pid}\t#{pane_start_path}",
                      "-c", str(root).replace("#", "##")]
            recipe_used = False
            recipes = Path.home() / ".config/panebell/recipes.json"
            if recipes.exists():
                for recipe in json.loads(recipes.read_text()):
                    if recipe["session"] == group and directory(recipe["path"]) == root:
                        argv = recipe["command"]
                        if not isinstance(argv, list) or not argv or not all(isinstance(a, str) and a for a in argv):
                            raise ValueError("A project recipe needs a non-empty command array")
                        launch.append("exec " + shlex.join(argv))
                        recipe_used = True
                        break
            proc = tmux(*cmd, *launch)
            key, _, start_path = proc.stdout.removesuffix("\n").partition("\t")
            row = _confirm_open_pane(group, key, root, recipe_path=start_path if recipe_used else None)
        view = view_name(req["client"], group)
        if tmux("has-session", "-t", "="+view, check=False).returncode == 0:
            select(view, row)
        return {"pane": row, "view": view}


def view_name(client, group):
    if not isinstance(client, str) or not re.fullmatch(r"[a-z0-9]{8,32}", client):
        raise ValueError("Invalid local terminal identifier")
    return VIEW + client + "-" + session(group)


def select(view, row):
    win = row["target"].split(":")[1].split(".")[0]
    tmux("select-window", "-t", "="+view+":"+win)
    tmux("select-pane", "-t", row["key"].split(":")[1])


def _private_view_minor():
    """Minor version for the known tmux 3.x private-client range, or zero."""
    try:
        result = tmux("-V", check=False)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 0
    match = re.fullmatch(r"tmux 3\.([2-7])(?:\.\d+)?[a-z]?", result.stdout.strip())
    return int(match[1]) if result.returncode == 0 and match else 0


def attach_isolated(view, row, *, plain=False, hyperlinks=False):
    if not os.isatty(0) or not os.isatty(1):
        raise ValueError("--active-pane requires an interactive terminal")
    # A fresh view cannot change another client's selected window or pane.
    view = VIEW + "i-" + uuid.uuid4().hex + "-" + view.removeprefix(VIEW)
    target = "=" + view
    if plain:
        # A grouped view would follow a neighbouring window on shell exit.
        # Link just one window, replacing only our short-lived placeholder.
        created = tmux("new-session", "-d", "-P", "-F", "#{session_id}:#{window_id}:#{window_index}",
                       "-s", view, "exec /bin/sleep 15")
        parts = created.stdout.strip().split(":")
        if len(parts) != 3 or not re.fullmatch(r"@[0-9]+", parts[1]) or not parts[2].isdigit():
            raise ValueError("Could not verify the private window")
        session_id, placeholder, index = parts
    else:
        created = tmux("new-session", "-d", "-P", "-F", "#{session_id}", "-s", view, "-t", "=" + row["session"])
        session_id = created.stdout.strip()
    if not re.fullmatch(r"\$[0-9]+", session_id):
        raise ValueError("Could not verify the isolated view")
    kill = "kill-session -t " + shlex.quote(session_id)
    try:
        window = row["target"].split(":")[1].split(".")[0]
        pane_id = row["key"].split(":")[1]
        condition = "#{m:*|" + row["key"] + "|*,#{P:|#{pid}:#{pane_id}:#{pane_pid}|}}"
        tmux("set-option", "-t", session_id, "set-titles", "on")
        # Private plain views can clip unused border cells without changing
        # any shared window options or resizing another attached client.
        title = view
        if plain:
            # Some title renderers run strftime before expanding formats.
            # Pass the literal percent-prefixed pane ID as data, not format text.
            tmux("set-option", "-t", session_id, "@pb_expected", row["key"])
            present = "#{m:*|#{@pb_expected}|*,#{P:|#{pid}:#{pane_id}:#{pane_pid}|}}"
            title += " #{?" + present + ",grid=#{window_width}x#{window_height},gone}"
        tmux("set-option", "-t", session_id, "set-titles-string", title)
        if plain:
            # Only this ephemeral client session loses the status line and prefix.
            for option, value in (("status", "off"), ("prefix", "None"), ("prefix2", "None")):
                tmux("set-option", "-t", session_id, option, value)
            dest = session_id + ":" + index
            link = shlex.join(["link-window", "-k", "-s", "=" + row["session"] + ":" + window, "-t", dest])
            check = "#{==:#{window_id}," + placeholder + "}"
            if tmux("if-shell", "-F", "-t", dest, check, link, "display-message -p changed").stdout.strip():
                raise ValueError("The private window changed before attachment")
        else:
            tmux("select-window", "-t", target + ":" + window)
        if not any(all(current[field] == row[field] for field in ("session", "key", "target"))
                   for current in panes()):
            raise ValueError("The selected pane changed before attachment")
        queue = shlex.join(["attach-session", "-f", "active-pane,ignore-size", "-t", target])
        queue += " ; " + shlex.join(["select-pane", "-t", pane_id])
        queue += " ; " + shlex.join(["set-option", "-t", session_id, "destroy-unattached", "on"])
        mismatch = kill + " ; display-message -p 'The selected pane changed before attachment'"
        # Advertise OSC 8 only for the requesting PTY. Never write shared
        # terminal-features or enable arbitrary terminal passthrough.
        client_features = ["-T", "hyperlinks"] if hyperlinks else []
        os.execvp("tmux", ["tmux", *client_features, "if-shell", "-F", "-t", session_id + ":", condition, queue, mismatch])
    except (OSError, ValueError, subprocess.SubprocessError):
        # Only remove the new session if it still has no attached client.
        tmux("if-shell", "-F", "-t", session_id + ":", "#{==:#{session_attached},0}", kill, check=False)
        raise


def attach(client, group, pane, *, active_pane=False, plain=False, hyperlinks=False):
    view = view_name(client, group)
    if plain and not active_pane:
        raise ValueError("--plain requires --active-pane")
    if hyperlinks and not plain:
        raise ValueError("--hyperlinks requires --active-pane and --plain")
    minor = _private_view_minor() if active_pane else 0
    if active_pane and not minor:
        raise ValueError("This tmux version does not support --active-pane")
    if hyperlinks and minor < 4:
        raise ValueError("This tmux version does not support --hyperlinks")
    row = next((p for p in panes() if p["session"] == group and p["key"] == pane), None)
    if not row:
        raise ValueError("The selected pane is no longer available")
    if active_pane:
        return attach_isolated(view, row, plain=plain, hyperlinks=hyperlinks)
    if tmux("has-session", "-t", "="+view, check=False).returncode:
        tmux("new-session", "-d", "-s", view, "-t", "="+group)
    tmux("set-option", "-t", "="+view+":", "set-titles", "on")
    tmux("set-option", "-t", "="+view+":", "set-titles-string", view)
    select(view, row)
    os.execvp("tmux", ["tmux", "attach-session", "-t", "="+view, ";",
                      "set-option", "-t", "="+view+":", "destroy-unattached", "on"])


def safe_panes():
    if not shutil.which("tmux"):
        return []
    try:
        return panes()
    except ValueError:
        return []


def atomic_write_text(path, content, backup_name=""):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    mode = (path.stat().st_mode & 0o777) if path.is_file() else 0o600
    if backup_name and path.is_file():
        bdir = BASE / "backups"
        bdir.mkdir(mode=0o700, parents=True, exist_ok=True)
        bpath = bdir / backup_name
        if not bpath.exists():
            original = path.read_bytes()
            with os.fdopen(os.open(bpath, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as backup:
                backup.write(original)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent,
                                     prefix="." + path.name + ".", delete=False) as out:
        out.write(content)
        tmp = Path(out.name)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def discover_projects(live, existing, home=None, prefer_tilde=True):
    if not isinstance(existing, list) or not all(isinstance(p, dict) for p in existing):
        raise ValueError("Configuration 'projects' must be a JSON array of objects")
    merged = list(existing)
    seen = set()
    names = {p.get("name", "") for p in merged if isinstance(p.get("name"), str)}
    home_resolved = (Path(home).expanduser().resolve() if home else Path.home().resolve()) if prefer_tilde else None
    remote_home = str(home or "").rstrip("/") if not prefer_tilde else ""

    for item in merged:
        sess, raw = item.get("session", ""), item.get("path", "")
        if not isinstance(sess, str) or not isinstance(raw, str) or not sess or not raw:
            continue
        if prefer_tilde:
            try:
                norm = str(Path(raw).expanduser().resolve())
            except OSError:
                norm = raw.rstrip("/") or "/"
        else:
            norm = raw.rstrip("/") or "/"
        seen.add((sess, norm))

    added = []
    for row in live:
        sess, raw = row.get("session", ""), row.get("path", "")
        if not sess or not raw or is_view(sess) or not SESSION.fullmatch(sess):
            continue
        if prefer_tilde:
            resolved = Path(raw).expanduser().resolve()
            if resolved == Path("/") or resolved == home_resolved:
                continue
            norm = str(resolved)
            out_path = "~/" + str(resolved.relative_to(home_resolved)) if resolved.is_relative_to(home_resolved) else norm
        else:
            norm = raw.rstrip("/") or "/"
            if norm == "/" or (remote_home and norm == remote_home):
                continue
            out_path = norm
        if (sess, norm) in seen:
            continue
        seen.add((sess, norm))
        leaf = Path(out_path.rstrip("/")).name or sess
        if leaf not in names:
            chosen = leaf
        elif f"{leaf} ({sess})" not in names:
            chosen = f"{leaf} ({sess})"
        else:
            parent = Path(out_path.rstrip("/")).parent.name or "root"
            chosen = f"{leaf} ({sess}:{parent})"
        names.add(chosen)
        entry = {"name": chosen, "session": sess, "path": out_path}
        merged.append(entry)
        added.append(entry)
    return merged, added


def merge_claude_hooks(settings_path, helper_cmd=DEFAULT_CLAUDE_HOOK, dry_run=False):
    if settings_path.is_symlink():
        raise ValueError("Refusing to replace a symlinked Claude settings file")
    raw = None
    if settings_path.exists():
        raw = settings_path.read_text(encoding="utf-8")
        try:
            data = json.loads(raw) if raw.strip() else {}
        except json.JSONDecodeError as exc:
            raise ValueError(f"Invalid JSON in {settings_path}: {exc}") from exc
        if not isinstance(data, dict):
            raise ValueError(f"Expected a JSON object in {settings_path}")
    else:
        data = {}

    hooks = data.get("hooks")
    if hooks is None:
        hooks = {}
    elif not isinstance(hooks, dict):
        raise ValueError(f"Expected 'hooks' in {settings_path} to be a JSON object")

    added = []
    for event_name in CLAUDE_EVENTS:
        groups = hooks.get(event_name)
        if groups is None:
            groups = []
        elif not isinstance(groups, list):
            raise ValueError(f"Expected 'hooks.{event_name}' in {settings_path} to be a list")
        already = any(
            isinstance(g, dict)
            and isinstance(g.get("hooks"), list)
            and any(
                isinstance(h, dict)
                and isinstance(h.get("command"), str)
                and "panebell.py" in h["command"]
                and "claude-hook" in h["command"]
                for h in g["hooks"]
            )
            for g in groups
        )
        if not already:
            group = {"hooks": [{"type": "command", "command": helper_cmd, "timeout": 4}]}
            if event_name == "PreToolUse":
                group["matcher"] = "^AskUserQuestion$"
            groups = list(groups) + [group]
            hooks[event_name] = groups
            added.append(event_name)

    if added and not dry_run:
        data["hooks"] = hooks
        if settings_path.is_symlink() or (settings_path.read_text(encoding="utf-8") if settings_path.exists() else None) != raw:
            raise ValueError("Claude settings changed during installation, please retry")
        atomic_write_text(settings_path, json.dumps(data, indent=2, ensure_ascii=False) + "\n",
                          backup_name="claude-settings.json.bak")
    return {"path": str(settings_path), "changed": bool(added), "added_events": added}


def install_claude(dry_run=False):
    """Add just the Claude observer. Do not reconfigure other agents or project lists."""
    root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude").expanduser()
    script = Path(__file__).absolute()
    command = f"exec python3 -B {shlex.quote(str(script))} claude-hook"
    return merge_claude_hooks(root / "settings.json", command, dry_run)


def _skip_toml_quoted(raw, i):
    quote = raw[i]
    triple = raw[i:i + 3] == quote * 3
    delim = quote * 3 if triple else quote
    i += len(delim)
    n = len(raw)
    while i < n:
        if quote == '"' and raw[i] == "\\":
            i += 2
            continue
        if raw.startswith(delim, i):
            i += len(delim)
            while triple and i < n and raw[i] == quote:
                i += 1
            return i
        if not triple and raw[i] == "\n":
            raise ValueError("Unterminated TOML string")
        i += 1
    raise ValueError("Unterminated TOML string")


def _scan_toml_top_level(raw):
    n = len(raw)
    i = 0
    entries = []
    while i < n:
        line_start = i
        while i < n and raw[i] in " \t\r":
            i += 1
        if i >= n:
            return n, entries
        if raw[i] in "\n#":
            while i < n and raw[i] != "\n":
                i += 1
            i += 1
            continue
        if raw[i] == "[":
            return line_start, entries

        parts = []
        while True:
            while i < n and raw[i] in " \t":
                i += 1
            if i < n and raw[i] in ('"', "'"):
                end_q = _skip_toml_quoted(raw, i)
                if end_q - i >= 6 and raw[i:i + 3] in ('"""', "'''"):
                    raise ValueError("Multiline key is invalid in TOML")
                token = json.loads(raw[i:end_q]) if raw[i] == '"' else raw[i + 1:end_q - 1]
                parts.append(token)
                i = end_q
            else:
                m = re.match(r"[A-Za-z0-9_-]+", raw[i:])
                if not m:
                    raise ValueError("Invalid TOML top-level key")
                parts.append(m.group(0))
                i += m.end()
            while i < n and raw[i] in " \t":
                i += 1
            if i < n and raw[i] == ".":
                i += 1
                continue
            break

        if i >= n or raw[i] != "=":
            raise ValueError("Expected '=' after TOML key")
        i += 1
        while i < n and raw[i] in " \t":
            i += 1
        val_start = i
        depth = 0
        val_end = i
        while i < n:
            ch = raw[i]
            if ch in ('"', "'"):
                i = _skip_toml_quoted(raw, i)
                val_end = i
                continue
            if ch in "[{":
                depth += 1
                i += 1
                val_end = i
                continue
            if ch in "]}":
                depth = max(0, depth - 1)
                i += 1
                val_end = i
                continue
            if ch == "#":
                while i < n and raw[i] != "\n":
                    i += 1
                if depth == 0:
                    break
                continue
            if ch == "\n":
                if depth == 0:
                    break
                i += 1
                continue
            if ch not in " \t\r":
                val_end = i + 1
            i += 1
        if depth != 0:
            raise ValueError("Unclosed bracket in TOML value")
        entries.append((tuple(parts), val_start, val_end))
        if i < n and raw[i] == "\n":
            i += 1
    return n, entries


def _parse_toml_str_array(expr):
    s = expr.strip()
    if not (s.startswith("[") and s.endswith("]")):
        raise ValueError("Expected TOML array for 'notify'")
    inner = s[1:-1]
    items = []
    i, n = 0, len(inner)
    expect_item = True
    while i < n:
        while i < n and inner[i] in " \t\r\n":
            i += 1
        if i < n and inner[i] == "#":
            while i < n and inner[i] != "\n":
                i += 1
            continue
        if i >= n:
            break
        if inner[i] == ",":
            if expect_item:
                raise ValueError("Unexpected comma in TOML array")
            expect_item = True
            i += 1
            continue
        if not expect_item or inner[i] not in ('"', "'"):
            raise ValueError("Expected string element in 'notify' array")
        end_q = _skip_toml_quoted(inner, i)
        quote = inner[i]
        triple = end_q - i >= 6 and inner[i:i + 3] == quote * 3
        if quote == '"' and not triple:
            items.append(json.loads(inner[i:end_q]))
        elif quote == "'" and not triple:
            items.append(inner[i + 1:end_q - 1])
        else:
            body = inner[i + 3:end_q - 3]
            if body.startswith("\n"):
                body = body[1:]
            elif body.startswith("\r\n"):
                body = body[2:]
            items.append(body if quote == "'" else json.loads('"' + body.replace('"', '\\"').replace("\n", "\\n") + '"'))
        i = end_q
        expect_item = False
    return items


def _verify_toml_if_supported(content):
    try:
        import tomllib  # Python 3.11+
    except ImportError:
        return
    tomllib.loads(content)


def merge_codex_notify(config_path, helper_path, python_cmd="python3", dry_run=False):
    helper_str = str(Path(helper_path).expanduser())
    target_argv = [python_cmd, helper_str, "codex-notify"]
    raw = config_path.read_text(encoding="utf-8") if config_path.exists() else ""
    _verify_toml_if_supported(raw)
    first_table, entries = _scan_toml_top_level(raw)
    notify_entries = [e for e in entries if e[0] == ("notify",)]
    if len(notify_entries) > 1:
        raise ValueError(f"Duplicate top-level 'notify' keys in {config_path}")

    mode = "unchanged"
    if notify_entries:
        _, vstart, vend = notify_entries[0]
        existing = _parse_toml_str_array(raw[vstart:vend])
        if len(existing) >= 3 and existing[2] == "codex-notify" and Path(existing[1]).name == "panebell.py":
            desired = [existing[0], helper_str, *existing[2:]]
            if existing == desired:
                return {"path": str(config_path), "changed": False, "mode": "unchanged", "notify": existing}
            mode = "updated"
        elif existing:
            forward_payload = json.dumps(existing, separators=(",", ":"), ensure_ascii=False)
            desired = [python_cmd, helper_str, "codex-notify", "--forward", forward_payload]
            mode = "chained"
        else:
            desired = target_argv
            mode = "set"
        rendered = json.dumps(desired, ensure_ascii=False)
        new_text = raw[:vstart] + rendered + raw[vend:]
    else:
        desired = target_argv
        mode = "set"
        line = "notify = " + json.dumps(desired, ensure_ascii=False) + "\n"
        if not raw:
            new_text = line
        elif first_table == 0:
            new_text = line + "\n" + raw
        else:
            head = raw[:first_table]
            tail = raw[first_table:]
            if not head.endswith("\n"):
                head += "\n"
            sep = "" if not tail or head.endswith("\n\n") else "\n"
            stripped = head.rstrip(" \t\r\n")
            new_text = (stripped + "\n" + line + sep + tail) if stripped else (line + ("\n" if tail else "") + tail)

    _verify_toml_if_supported(new_text)
    if not dry_run:
        atomic_write_text(config_path, new_text, backup_name="codex-config.toml.bak")
    return {"path": str(config_path), "changed": True, "mode": mode, "notify": desired}


def _agent_detected(flag, config_file, binary_name, extra_bins=()):
    if flag is not None:
        return flag
    return (
        config_file.exists()
        or config_file.parent.is_dir()
        or bool(shutil.which(binary_name))
        or any(Path(p).is_file() for p in extra_bins)
    )


def setup_inputs(args):
    cfg_path = Path(args.config).expanduser() if args.config else CONFIG
    existing_cfg = {} if args.host_only else read_settings(cfg_path)
    existing_cfg.setdefault("projects", [])
    profile = {} if args.host_only else read_settings(profile_dir() / "connection.json")
    requested = {"sshHost": args.ssh_host} if args.ssh_host is not None else existing_cfg
    alias = host(requested, profile)
    settings = {**existing_cfg, **profile}
    if alias:
        remote_command(settings)
    return cfg_path, existing_cfg, alias, settings.get("remoteHelper")


def run_setup(args):
    cfg_path, existing_cfg, alias, custom_helper = setup_inputs(args)
    helper_path = Path(args.helper_path).expanduser() if args.helper_path else (Path.home() / ".local/lib/panebell/panebell.py")
    report = {"mode": "host-only" if args.host_only else ("ssh" if alias else "local"), "dry_run": args.dry_run}

    def save_config(merged, added):
        changed = (not cfg_path.exists() or existing_cfg.get("sshHost", "") != alias
                   or "ssh_host" in existing_cfg or bool(added))
        if changed and not args.dry_run:
            existing_cfg.pop("ssh_host", None)
            existing_cfg.update(sshHost=alias, projects=merged)
            atomic_write_text(cfg_path, json.dumps(existing_cfg, indent=2, ensure_ascii=False) + "\n",
                              backup_name="config.json.bak")
        return {"path": str(cfg_path), "changed": changed, "total_projects": len(merged), "added_projects": added}

    if alias and not args.host_only:
        ssh_cmd = SSH + ["-o", "BatchMode=yes", "-o", "ControlMaster=auto", "-o", "ControlPersist=120", "-o", "ControlPath=~/.ssh/pb-%C"]
        remote_dest = shlex.quote(custom_helper) if custom_helper else '"$HOME/.local/lib/panebell/panebell.py"'
        remote_flags = ["setup", "--host-only", "--json"]
        if args.dry_run:
            remote_flags.append("--dry-run")
        if args.claude is True:
            remote_flags.append("--claude")
        elif args.claude is False:
            remote_flags.append("--no-claude")
        if args.codex is True:
            remote_flags.append("--codex")
        elif args.codex is False:
            remote_flags.append("--no-codex")
        if args.dry_run:
            probe = subprocess.run(
                ssh_cmd + [alias, "python3 - " + " ".join(shlex.quote(f) for f in remote_flags)],
                input=Path(__file__).resolve().read_text(encoding="utf-8"),
                text=True, timeout=25, capture_output=True,
            )
        else:
            install_and_run = (
                f'target={remote_dest}; dir=$(dirname "$target"); mkdir -p "$dir"; '
                'tmp=$(mktemp "$dir/.install.XXXXXX"); cat > "$tmp"; chmod 755 "$tmp"; mv "$tmp" "$target"; '
                'python3 "$target" ' + " ".join(shlex.quote(f) for f in remote_flags)
            )
            probe = subprocess.run(
                ssh_cmd + [alias, install_and_run],
                input=Path(__file__).resolve().read_text(encoding="utf-8"),
                text=True, timeout=25, capture_output=True,
            )
        if probe.returncode:
            raise ValueError(probe.stderr.strip() or f"SSH setup on '{alias}' failed (verify 'ssh {alias} true')")
        remote_rep = json.loads(probe.stdout)
        merged_projects, added_projects = discover_projects(
            remote_rep.get("live_panes", []),
            existing_cfg.get("projects", []),
            home=remote_rep.get("home", ""),
            prefer_tilde=False,
        )
        report.update({
            "ssh_host": alias,
            "config": save_config(merged_projects, added_projects),
            "claude": remote_rep.get("claude"),
            "codex": remote_rep.get("codex"),
        })
        return report

    if not args.dry_run and Path(__file__).resolve() != helper_path.resolve():
        helper_path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile("wb", dir=helper_path.parent, prefix=".install.", delete=False) as out:
            out.write(Path(__file__).resolve().read_bytes())
            tmp_h = Path(out.name)
        os.chmod(tmp_h, 0o755)
        os.replace(tmp_h, helper_path)

    live = safe_panes()
    if args.host_only:
        report["home"] = str(Path.home())
        report["live_panes"] = live
    else:
        merged_projects, added_projects = discover_projects(live, existing_cfg.get("projects", []), prefer_tilde=True)
        report["config"] = save_config(merged_projects, added_projects)

    home = Path.home()
    claude_path = Path(args.claude_settings).expanduser() if args.claude_settings else (home / ".claude/settings.json")
    if args.claude_settings or _agent_detected(
        args.claude, claude_path, "claude", (home / ".local/bin/claude", home / ".claude/local/claude")
    ):
        custom_hook = DEFAULT_CLAUDE_HOOK if helper_path == (home / ".local/lib/panebell/panebell.py") else f"python3 {shlex.quote(str(helper_path))} claude-hook"
        report["claude"] = merge_claude_hooks(claude_path, helper_cmd=custom_hook, dry_run=args.dry_run)
    else:
        report["claude"] = {"path": str(claude_path), "changed": False, "skipped": "not_detected"}

    codex_home = Path(os.environ.get("CODEX_HOME") or (home / ".codex")).expanduser()
    codex_path = Path(args.codex_config).expanduser() if args.codex_config else (codex_home / "config.toml")
    if args.codex_config or _agent_detected(args.codex, codex_path, "codex", (home / ".local/bin/codex",)):
        report["codex"] = merge_codex_notify(codex_path, helper_path=helper_path, dry_run=args.dry_run)
    else:
        report["codex"] = {"path": str(codex_path), "changed": False, "skipped": "not_detected"}
    return report


def format_setup_summary(rep):
    prefix = "[dry-run] " if rep.get("dry_run") else ""
    lines = []
    cfg = rep.get("config")
    if cfg:
        added = len(cfg["added_projects"])
        lines.append(f"{prefix}Settings: {cfg['path']} ({cfg['total_projects']} project(s), {added} added)")
        for item in cfg["added_projects"]:
            lines.append(f"  + {item['name']} ({item['session']} -> {item['path']})")
    claude = rep.get("claude") or {}
    if claude.get("skipped"):
        lines.append(f"{prefix}Claude Code: skipped ({claude['path']} not detected; pass --claude to create)")
    elif claude.get("changed"):
        lines.append(f"{prefix}Claude Code: merged {', '.join(claude['added_events'])} in {claude['path']}")
    else:
        lines.append(f"{prefix}Claude Code: already configured in {claude['path']}")
    codex = rep.get("codex") or {}
    if codex.get("skipped"):
        lines.append(f"{prefix}Codex CLI: skipped ({codex['path']} not detected; pass --codex to create)")
    elif codex.get("changed"):
        lines.append(f"{prefix}Codex CLI: {codex['mode']} notify in {codex['path']}")
    else:
        lines.append(f"{prefix}Codex CLI: already configured in {codex['path']}")
    return "\n".join(lines)


SHELL_COMMANDS = {"bash", "zsh", "sh", "-bash", "-zsh", "fish", "dash"}
CONSOLE_FIELDS = (
    "#{session_name}\t#{window_index}\t#{pane_index}\t#{pid}:#{pane_id}:#{pane_pid}\t"
    "#{pane_dead}\t#{window_name}\t#{pane_current_path}\t#{pane_current_command}\t"
    "#{pane_active}\t#{window_activity}"
)


def _clean_tail_lines(raw_output):
    lines = [line.rstrip() for line in raw_output.splitlines() if line.strip()]
    return lines[-24:]


def _looks_like_waiting_input(tail):
    for raw in reversed(tail[-8:]):
        clean = raw.strip()
        if not clean:
            continue
        if clean.startswith(("? for shortcuts", "Quota ·", "accept-edits", "plan mode", "shift+tab")):
            continue
        if re.fullmatch(r"[─━═╭╮╰╯│\s]+", clean):
            continue
        return clean in (">", "›", "❯") or re.fullmatch(r"[>›❯]\s*", clean) is not None
    return False


def console_snapshot():
    res = tmux("list-panes", "-a", "-F", CONSOLE_FIELDS, check=False)
    live_rows = []
    now = time.time()
    if res.returncode == 0:
        for line in res.stdout.splitlines():
            row = line.split("\t", 9)
            if len(row) != 10:
                continue
            group, win_s, pane_s, key, dead, name, path, cmd, active_s, act_s = row
            if is_view(group) or not SESSION.fullmatch(group) or dead != "0" or not PANE.fullmatch(key):
                continue
            pane_id = key.split(":")[1]
            age = max(0.0, now - float(act_s)) if act_s.isdigit() else None
            base_state = "idle" if cmd in SHELL_COMMANDS else "running"
            tail = []
            if base_state != "idle":
                # A cleared question can remain in scrollback after a TUI redraw.
                cap = tmux("capture-pane", "-p", "-J", "-t", pane_id, check=False)
                if cap.returncode == 0 and cap.stdout:
                    tail = _clean_tail_lines(cap.stdout)
                    if _looks_like_waiting_input(tail):
                        base_state = "waiting_input"
            live_rows.append({
                "target": f"{group}:{win_s}.{pane_s}",
                "task_id": "tmux:" + key,
                "key": key,
                "session": group,
                "window": int(win_s),
                "pane": int(pane_s),
                "name": name,
                "command": cmd,
                "path": path,
                "active": active_s == "1",
                "state": base_state,
                "wait_kind": "",
                "summary": tail[-1] if tail else "",
                "tail": tail,
                "preview": tail[-5:],
                "activity_age_seconds": age,
            })

    return console_events(live_rows, include_text=True)


def console_events(live_rows, *, include_text):
    completions = []
    for ev in inbox():
        if ev["state"] == "waiting":
            matched = None
            if ev["pane"]:
                matched = next((r for r in live_rows if r["key"] == ev["pane"]), None)
            elif ev["session"] and ev["path"]:
                matched = next((r for r in live_rows if r["session"] == ev["session"] and r["path"] == ev["path"]), None)
            if matched is not None and (include_text or matched["state"] != "unknown"
                                        or matched.get("state_source") == "screen"):
                matched["state"] = "waiting"
                matched["wait_kind"] = "permission" if include_text else "approval"
                if include_text and ev["summary"]:
                    matched["summary"] = ev["summary"]
                    matched["preview"] = [ev["summary"]]
                elif not include_text:
                    matched.update(confidence="observed", state_source="event")
        elif ev["state"] == "complete":
            pane_ref = ev["pane"] or ""
            if pane_ref and not pane_ref.startswith("tmux:"):
                pane_ref = "tmux:" + pane_ref
            completion = {
                "id": ev["id"],
                "name": ev["name"] or ev["id"],
                "session": ev["session"] or "",
                "path": ev["path"] or "",
                "pane": pane_ref,
                "stamp": ev["stamp"],
            }
            if include_text:
                completion["summary"] = ev["summary"] or ""
            completions.append(completion)
    return {"ok": True, "panes": live_rows, "standalone_completions": completions,
            "agent_signals_v1": agent_signals(), "app_activity_v1": app_activity()}


def process_sample():
    """Return process identities and direct children from one host-wide sample."""
    try:
        proc = subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,pgid=,tpgid=,lstart=,comm="],
                              env={**os.environ, "LC_ALL": "C"}, capture_output=True, text=True,
                              errors="replace", timeout=4)
    except (OSError, subprocess.SubprocessError):
        return None, {}
    if proc.returncode or not proc.stdout.strip():
        return None, {}
    processes, children = {}, {}
    for line in proc.stdout.splitlines():
        parts = line.split(None, 9)
        if len(parts) != 10 or not all(re.fullmatch(r"-?[0-9]+", p) for p in parts[:4]):
            return None, {}
        pid, ppid, pgid, tpgid = map(int, parts[:4])
        started = " ".join(parts[4:9])
        if not re.fullmatch(r"[A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]{1,2} [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9]{4}", started):
            return None, {}
        processes[pid] = (ppid, pgid, tpgid, started, Path(parts[9]).name)
        children.setdefault(ppid, []).append(pid)
    return processes, children


def foreground_observation(pane_pid, processes, children):
    pane = processes.get(pane_pid)
    if pane is None or pane[2] <= 0:
        return None
    leader = pane[2]
    descendants = {pane_pid}
    pending = [pane_pid]
    while pending:
        for child in children.get(pending.pop(), ()):
            if child not in descendants:
                descendants.add(child)
                pending.append(child)
    fg = processes.get(leader)
    if fg is None or leader not in descendants or fg[1] != leader or fg[2] != leader:
        return None
    members = [(pid, processes[pid]) for pid in sorted(descendants)]
    return pane, leader, fg, members


def _menu_control(lines, start, pattern, allow_wrap):
    """Join only rows that form one complete control, never arbitrary prose."""
    for stop in range(start + 1, min(len(lines), start + (3 if allow_wrap else 1)) + 1):
        if re.fullmatch(pattern, " ".join(lines[start:stop]), re.I):
            return stop
    return None


def _command_footer(lines, index, selected, detailed):
    end = _menu_control(lines, index, r"↑\s*/?\s*↓\s*(?:to\s+)?Navigate\b.*", detailed)
    if end is None:
        return 0
    # The navigation legend itself may wrap just above the cancel shortcut.
    if detailed:
        for _ in range(2):
            if end >= len(lines) or not re.match(r"(?:[·•]\s*)?(?:details\b|tab\b|ctrl\+|enter\b)", lines[end], re.I):
                break
            end += 1
    cancel = _menu_control(lines, end, r"esc (?:to )?cancel\b.*", detailed)
    if cancel is None and not selected:
        return 0
    end = cancel or end
    if end < len(lines) and re.match(r"Quota\s*[·:]", lines[end], re.I):
        end += 1
        if detailed and end < len(lines) and re.fullmatch(r"\d{1,3}%\s+(?:remaining|left)", lines[end], re.I):
            end += 1
    return end


def _command_menu_end(lines, *, detailed=True):
    """Only a complete sequence of options followed by live controls can block."""
    for start in range(len(lines) - 4, -1, -1):
        first = _menu_control(lines, start, r"Run this command\?", detailed)
        if first is None:
            continue
        index = _menu_control(lines, first, r"[>›❯→]?\s*1\.\s*Yes,\s*run (?:this )?command", detailed)
        if index is None:
            continue
        selected = lines[first].startswith((">", "›", "❯", "→"))
        number, details = 1, 0
        while index < len(lines) - 1:
            line = lines[index]
            option = re.match(r"([>›❯→]?)\s*([1-9]\d?)\.\s*\S", line)
            if not option:
                # Only intermediate choices can have a separate scope or
                # description. Do not bridge a new prompt, result or spinner.
                if (not detailed or number == 1 or details >= 5 or _codex_progress(line)
                        or re.match(r"[>›❯→↑✓✔✗✘●◦•⠁-⣿]|\d+[.)]|esc (?:to )?cancel\b|Run this command\?", line, re.I)):
                    break
                details += 1
                index += 1
                continue
            if int(option[2]) != number + 1 or (selected and option[1]):
                break
            selected = selected or bool(option[1])
            number += 1
            details = 0
            stop = _menu_control(lines, index, r"[>›❯→]?\s*\d+\.\s*No,\s*cancel", detailed)
            if stop is not None:
                return _command_footer(lines, stop, selected, detailed)
            index += 1
    return 0


def _codex_composer(screen, cursor_from_bottom):
    """Exclude the unsent draft only if the cursor is inside the bottom composer."""
    if cursor_from_bottom is None or cursor_from_bottom < 0:
        return None
    # The Codex capture preserves physical rows, including blank footers.
    rows = screen.splitlines()
    cursor = len(rows) - 1 - cursor_from_bottom
    if not 0 <= cursor < len(rows):
        return None
    prompt = re.compile(r"›(?:\s+.*)?")
    rules = [i for i in range(max(0, cursor - 24), len(rows))
             if re.fullmatch(r"[─━]{8,}", rows[i].strip())]
    if len(rules) >= 2:
        top, bottom = rules[-2:]
        if (top < cursor < bottom and len(rows) - bottom <= 9
                and len(rows[top].strip()) == len(rows[bottom].strip())
                and prompt.fullmatch(rows[top + 1].strip())):
            return "\n".join(rows[:top] + rows[bottom + 1:])
    # Color-only themes can omit the borders. A wrapped draft has a
    # continuous run of indented rows between the prompt and cursor.
    if cursor_from_bottom <= 8:
        for start in range(cursor, max(-1, cursor - 24), -1):
            if prompt.fullmatch(rows[start].strip()):
                return "\n".join(rows[:start] + rows[cursor + 1:])
            if not rows[start].startswith("  ") or not rows[start].strip() or _codex_progress(rows[start].strip()):
                break
    return None


def _codex_progress(line):
    return bool(re.fullmatch(r"(?:[•●◦]\s*)?(?:working|thinking|generating)(?:[. …]*|\s*\(.*\))", line, re.I)
                or re.fullmatch(r"(?:esc to (?:interrupt|cancel|stop)|ctrl\+c to interrupt)(?:\s*[·•].*)?", line, re.I)
                or re.search(r"(?:^|\s)(?:[•·]\s*|\(\s*)(?:esc to (?:interrupt|cancel|stop)|ctrl\+c to interrupt)\b",
                             line, re.I))


def screen_wait_kind(screen, *, cursor_from_bottom=None, agy=True):
    """Infer a visible prompt from nearby screen lines and the associated controls."""
    context = _codex_composer(screen, cursor_from_bottom)
    if context is not None:
        screen = context
    lines = [line.strip(" \t│┃╭╮╯╰─━") for line in _clean_tail_lines(screen)]
    lines = [line for line in lines if line]
    # The menu has its own "esc to cancel" hint. It is neither work in progress
    # nor evidence that a newer prompt below that menu is busy.
    end = _command_menu_end(lines, detailed=agy)
    if end and end == len(lines):
        return "approval"
    lines = lines[end:][-12:]
    progress = re.compile(r"^(?:[●✔◦]\s*)?(?:edited|ran |finished|working|thinking|generating)\b", re.I)
    for index in range(len(lines) - 1, -1, -1):
        line = lines[index]
        below = "\n".join(lines[index + 1:index + 7])
        if progress.match(line):
            break
        if re.match(r"^(?:allow |accept |grant |do you trust ).*\?", line, re.I) and re.search(
                r"(?:^|\n)[>›❯ ]*\d+\.\s*(?:yes|no)\b", below, re.I):
            return "approval"
        if re.match(r"^(?:question \d+/\d+:|\? \d+ questions?\b)", line, re.I) and re.search(
                r"(?:^|\n)(?:[>›❯ ]*\d+\.\s*\S|submit all\b|shift\+.*to answer)", below, re.I):
            return "question"
        if re.match(r"^(?:how(?:'s| is) .*\?|what went wrong\?|mind telling us more\?)", line, re.I) and (
                re.search(r"\bgood\b.*\bfine\b.*\bbad\b|\bbad\b.*\bfine\b.*\bgood\b", below, re.I)
                or re.search(r"(?:^|\n)\d+\.\s*\S[\s\S]*\b(?:skip|cancel|dismiss)\b", below, re.I)):
            return "survey"
    # A TUI can keep an editable input field on screen while still generating.
    # Treat a placeholder as a weak cue only alongside its own footer.
    tail = lines[-7:]
    if cursor_from_bottom is None:
        busy = any(re.search(r"\b(?:esc to (?:interrupt|cancel|stop)|ctrl\+c to interrupt)\b", s, re.I)
                   or re.match(r"^(?:[•●◦]\s*)?(?:working|thinking|generating)\b", s, re.I) for s in tail)
    else:
        # A status control must look like a status control. The final answer
        # can itself discuss "esc to interrupt" or print a working directory.
        busy = any(_codex_progress(s) for s in lines)
    if busy:
        return ""
    if context is not None:
        return "prompt"
    for i in range(len(tail) - 1, -1, -1):
        if not re.fullmatch(r"›(?:\s+.*)?", tail[i]):
            continue
        after = tail[i + 1:]
        if after and all(re.search(r"^(?:(?:← for agents\s*·\s*)?\? for shortcuts|"
                                   r"(?:gpt-|o[134](?:-| )).{0,160}·|\d+% context (?:left|remaining)\b|"
                                   r"context \d+% (?:left|remaining)\b|[─━]+$)", s, re.I) for s in after):
            return "prompt"
        break
    if _looks_like_waiting_input(lines):
        return "prompt"
    # Codex stays resident between turns. A foreground process alone does
    # not attest to an active turn, even when the input is off screen.
    return None if cursor_from_bottom is not None else ""


_CLOSE_FORMAT = ("#{pid}/#{session_id}/#{window_id}/#{window_index}/#{session_windows}/"
                 "#{window_linked_sessions}/#{P:#{pane_id}.#{pane_pid}.#{pane_dead}|}/"
                 "#{window_linked_sessions_list}/#{session_name}")


def _close_members(key, group, index, started):
    """Resolve one exact source, including all its panes and all linked views."""
    target = "=" + group + ":" + str(index)
    fmt = (_CLOSE_FORMAT + "\t#{pane_index}\t#{pid}:#{pane_id}:#{pane_pid}\t#{pane_dead}\t"
           "#{?" + TMUX_NAME_CONTROL + ",,#{window_name}}")
    output = tmux("list-panes", "-t", target, "-F", fmt).stdout
    rows = [line.split("\t") for line in output.splitlines()]
    info = _window_info(key.split(":")[0], group, index, rows, process_sample())
    if sum(p["key"] == key and p["pane_lstart"] == started for p in info["panes"]) != 1:
        raise ValueError("Pane membership changed")
    return target, rows[0][0], info


def _window_info(server_id, group, index, rows, sample):
    if not rows or len(rows) > 128 or any(len(row) != 5 or row[0] != rows[0][0] for row in rows):
        raise ValueError("Incomplete window membership")
    guard, _, _, _, title = rows[0]
    # Only decimal ids and strictly validated session names enter the format.
    # Never interpolate a title, command or path into a tmux expression.
    fields = guard.split("/")
    if len(fields) != 9:
        raise ValueError("Cannot verify the linked sessions")
    server, sid, wid, win, windows, count, members, linked, source = fields
    if (server != server_id or source != group or win != str(index)
            or not re.fullmatch(r"\$[0-9]+", sid) or not re.fullmatch(r"@[0-9]+", wid)
            or not re.fullmatch("[1-9][0-9]*", windows) or not re.fullmatch("[0-9]+", count)):
        raise ValueError("Window instance changed")
    links = linked.split(",")
    # Some tmux versions report a link count excluding the source session.
    # Use the full name list as authority and recheck the exact server format.
    if (int(count) not in (len(links), len(links) - 1) or links.count(group) != 1 or
            any(name not in (group, group + "__mac") and not re.fullmatch(r"pb-view-[a-zA-Z0-9_-]{1,180}", name)
                for name in links)):
        raise ValueError("Window is linked to another project session")
    processes, children = sample
    if processes is None:
        raise ValueError("Cannot verify the window processes")
    panes = []
    signature = ""
    for _, number, current, dead, name in rows:
        if (dead != "0" or name != title or not re.fullmatch(r"[0-9]+", number)
                or not re.fullmatch(r"[0-9]+:%[0-9]+:[0-9]+", current)):
            raise ValueError("Cannot verify the pane identity")
        pid, pane, shell = current.split(":")
        obs = foreground_observation(int(shell), processes, children)
        if not obs or pid != server:
            raise ValueError("Cannot verify the foreground process")
        root, leader, fg, _ = obs
        panes.append(dict(key=current, pane=int(number), pane_lstart=root[3], fg_pid=leader,
                          fg_lstart=fg[3], command=fg[4]))
        signature += pane + "." + shell + ".0|"
    if (signature != members or len({p["pane"] for p in panes}) != len(panes)
            or len({p["key"] for p in panes}) != len(panes)):
        raise ValueError("Pane membership changed")
    info = dict(session=group, window=index, window_id=wid, name=title, panes=panes,
                last_window=int(windows) == 1, mirrors=len(links) - 1)
    return info


def _close_request(req):
    required = {"action", "protocol_version", "key", "session", "window", "pane_lstart"}
    execute = req.get("confirmed") is True
    if execute:
        required.update(("confirmed", "preview_id", "issued_at"))
    if set(req) != required or req.get("protocol_version") != 1:
        raise ValueError("Invalid close request")
    group = session(req["session"])
    key, index, start = req["key"], req["window"], req["pane_lstart"]
    if ("__mac" in group or not isinstance(key, str) or not re.fullmatch(r"[0-9]+:%[0-9]+:[0-9]+", key)
            or type(index) is not int or not 0 <= index <= 2**31 - 1
            or not isinstance(start, str) or not 1 <= len(start) <= 128):
        raise ValueError("Invalid window identity")
    now = int(time.time())
    issued = req.get("issued_at", now)
    if (type(issued) is not int or not 0 <= now - issued <= 60 or
            (execute and (not isinstance(req["preview_id"], str) or
                          not re.fullmatch("[0-9a-f]{64}", req["preview_id"])))):
        raise ValueError("Invalid or expired confirmation")
    return key, group, index, start, issued, execute


_SESSION_FORMAT = _CLOSE_FORMAT + "/#{P:#{pane_id}:#{pane_current_command}|}"
_VIEW_FORMAT = "#{session_id}/#{session_name}/#{session_group}/#{session_windows}/#{@pb_expected}"


def _view_guards(group, guards, windows):
    """Validate grouped peers and exact single-window host views, never just a prefix."""
    linked = {}
    for guard, window in zip(guards, windows):
        for name in guard.split("/")[7].split(","):
            if name != group:
                linked.setdefault(name, []).append(window)
    if not linked:
        return []
    if len(linked) > 128:
        raise ValueError("Too many linked sessions")
    snapshots = []
    family = None
    for name in [group] + sorted(linked):
        if name not in (group, group + "__mac") and not re.fullmatch(
                r"pb-view-(?:i-[0-9a-f]{32}-)?[a-z0-9]{8,32}-" + re.escape(group), name):
            raise ValueError("Unrecognized session link")
        value = tmux("display-message", "-p", "-t", "=" + name + ":", _VIEW_FORMAT).stdout.strip()
        fields = value.split("/")
        if (len(fields) != 5 or fields[1] != name or not re.fullmatch(r"\$[0-9]+", fields[0])
                or not re.fullmatch(r"[a-zA-Z0-9_$-]{0,180}", fields[2])
                or not re.fullmatch(r"[1-9][0-9]{0,5}", fields[3])):
            raise ValueError("Linked session changed")
        sid, _, peer, count, expected = fields
        if name == group:
            if sid != guards[0].split("/")[1] or int(count) != len(windows) or expected:
                raise ValueError("Project session changed")
            family = peer
        elif peer and peer == family:
            if int(count) != len(windows) or len(linked[name]) != len(windows) or expected:
                raise ValueError("Group membership changed")
        elif (peer or count != "1" or len(linked[name]) != 1 or
              not re.fullmatch(r"pb-view-i-[0-9a-f]{32}-[a-z0-9]{8,32}-" + re.escape(group), name)
              or expected not in {p["key"] for p in linked[name][0]["panes"]}):
            raise ValueError("Window is linked to an unrelated session")
        snapshots.append(value)
    return snapshots


def _session_members(key, group, index, started):
    """Check every window in a single session snapshot, pinned by one live pane."""
    target = "=" + group + ":"
    fmt = (_SESSION_FORMAT + "\t#{pane_index}\t#{pid}:#{pane_id}:#{pane_pid}\t#{pane_dead}\t"
           "#{?" + TMUX_NAME_CONTROL + ",,#{window_name}}")
    rows = tmux("list-panes", "-s", "-t", target, "-F", fmt).stdout.splitlines()
    if not 1 <= len(rows) <= 512:
        raise ValueError("Incomplete session membership")
    partitions = {}
    for line in rows:
        row = line.split("\t")
        if len(row) != 5:
            raise ValueError("Cannot verify the window name")
        partitions.setdefault(row[0], []).append(row)
    if len(partitions) > 128:
        raise ValueError("Too many windows to verify")
    sample = process_sample()
    windows, guards, seen = [], [], set()
    sid = None
    for guard, members in partitions.items():
        fields = guard.split("/")
        if (len(fields) != 10 or not re.fullmatch("[0-9]{1,10}", fields[3])
                or fields[4] != str(len(partitions)) or (sid is not None and fields[1] != sid)):
            raise ValueError("Session changed")
        sid = fields[1]
        number = int(fields[3])
        # This format is compared literally by tmux. Reject special characters.
        commands = re.findall(r"(%[0-9]+):[A-Za-z0-9_+@. -]{1,100}\|", fields[9])
        if (not re.fullmatch(r"(?:%[0-9]+:[A-Za-z0-9_+@. -]{1,100}\|)+", fields[9])
                or commands != [row[2].split(":")[1] for row in members]):
            raise ValueError("Cannot verify the foreground command")
        base = guard.rsplit("/", 1)[0]
        info = _window_info(key.split(":")[0], group, number, [[base] + row[1:] for row in members], sample)
        if any(p["key"] in seen for p in info["panes"]):
            raise ValueError("Duplicate pane identity")
        seen.update(p["key"] for p in info["panes"])
        windows.append(info)
        guards.append(guard)
    if (len({w["window_id"] for w in windows}) != len(windows)
            or len({w["window"] for w in windows}) != len(windows)
            or not any(w["window"] == index and any(p["key"] == key and p["pane_lstart"] == started
                       for p in w["panes"]) for w in windows)):
        raise ValueError("Selected session instance changed")
    views = _view_guards(group, guards, windows)
    return target, (guards, views), dict(session=group, windows=windows)


def close_session(req):
    """Confirm all members together. Never re-resolve a numbered window after closing a sibling."""
    key, group, index, start, issued, execute = _close_request(req)
    target, (guards, views), info = _session_members(key, group, index, start)
    scope = ["session-v1", key, index, start, guards, views, info, issued]
    digest = hashlib.sha256(json.dumps(scope, sort_keys=True).encode()).hexdigest()
    if not execute:
        return dict(preview=dict(**info, preview_id=digest, issued_at=issued))
    if req["preview_id"] != digest:
        raise ValueError("The selected session changed")
    # The server re-evaluates the entire session in one queue condition before
    # any mutation. Only validated numeric window IDs enter the command list.
    # Targeting those windows also retires their private linked views.
    expected = "".join(g + "~" for g in guards).replace(",", "#,")
    condition = "#{==:#{W:" + _SESSION_FORMAT + "~}," + expected + "}"
    for view in views:
        sid = view.split("/")[0]
        current = "#{S:#{?#{==:#{session_id}," + sid + "}," + _VIEW_FORMAT + ",}}"
        condition = "#{&&:" + condition + ",#{==:" + current + "," + view + "}}"
    if len(condition) > 60000:
        raise ValueError("Session too large for a safe confirmation")
    commands = ["kill-window -t " + w["window_id"] for w in info["windows"]]
    result = tmux("if-shell", "-F", "-t", target, condition,
                  " ; ".join(commands + ["display-message -p closed"]), "display-message -p changed")
    if result.stdout.strip() != "closed":
        raise ValueError("Session membership changed before closure")
    return dict(closed=True, preview_id=digest)


def close_window(req):
    """Preview first. A confirmation can only close the exact previewed window."""
    key, group, index, start, issued, execute = _close_request(req)
    target, guard, info = _close_members(key, group, index, start)
    digest = hashlib.sha256(json.dumps([key, guard, info, issued], sort_keys=True).encode()).hexdigest()
    if not execute:
        return dict(preview=dict(**info, preview_id=digest, issued_at=issued))
    if req["preview_id"] != digest:
        raise ValueError("The selected window changed")
    # Evaluate membership again on the server queue. kill-window always targets
    # the immutable window ID, never the user-visible index, even on renumber.
    condition = "#{==:" + _CLOSE_FORMAT + "," + guard.replace(",", "#,") + "}"
    result = tmux("if-shell", "-F", "-t", target, condition,
                  "kill-window -t " + info["window_id"] + " ; display-message -p closed",
                  "display-message -p changed")
    if result.stdout.strip() != "closed":
        raise ValueError("Window membership changed before closure")
    return dict(closed=True, preview_id=digest)


def _history_target(key, started):
    """Check the server, pane, root PID and its birth before and after a private read."""
    _, target, pid = key.split(":")
    fields = ("#{pid}:#{pane_id}:#{pane_pid} #{pane_dead} #{pane_width} "
              "#{pane_height} #{history_size} #{alternate_on}")
    parts = tmux("display-message", "-p", "-t", target, fields).stdout.split()
    if (len(parts) != 6 or parts[:2] != [key, "0"] or parts[5] not in ("0", "1")
            or not all(re.fullmatch(r"[0-9]{1,10}", value) for value in parts[2:5])):
        raise ValueError("Pane instance unavailable")
    stamp = subprocess.run(["ps", "-p", pid, "-o", "lstart="], env={**os.environ, "LC_ALL": "C"},
                           capture_output=True, text=True, timeout=1)
    if stamp.returncode or " ".join(stamp.stdout.split()) != started:
        raise ValueError("Pane instance changed")
    return tuple(map(int, parts[2:]))


def scrollback_snapshot(req):
    """One requested pane, plain text only. Never enter copy mode, query the inbox or save text."""
    args = req["scrollback"]
    if (set(req) != {"action", "protocol_version", "scrollback"} or not isinstance(args, dict)
            or set(args) != {"key", "pane_lstart", "limit"}):
        raise ValueError("Invalid scrollback request")
    key, started, limit = args["key"], args["pane_lstart"], args["limit"]
    if (not isinstance(key, str) or not re.fullmatch(r"[0-9]{1,20}:%[0-9]{1,20}:[0-9]{1,20}", key)
            or not isinstance(started, str) or not started or len(started) > 64
            or type(limit) is not int or not 1 <= limit <= 5000):
        raise ValueError("Invalid scrollback target or limit")
    width, height, history, alternate = _history_target(key, started)
    # Bound the number of physical cells passed to tmux, even for very wide terminals.
    if min(width, height) < 1 or width * height > 1048576:
        raise ValueError("Invalid pane dimensions")
    lines = min(history, limit, 1048576 // width - height)
    result = tmux("capture-pane", "-p", "-J", "-S", str(-lines), "-t", key.split(":")[1], check=False)
    if result.returncode or _history_target(key, started)[3] != alternate:
        raise ValueError("Unable to verify pane capture")
    text = re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]", "", result.stdout)
    payload = "\n".join(line.rstrip(" ") for line in text.split("\n")).encode("utf-8")
    truncated = history > lines or len(payload) > 524288
    return dict(ok=True, scrollback=dict(key=key, pane_lstart=started, alternate=bool(alternate),
                                         truncated=truncated, text=payload[-524288:].decode("utf-8", "ignore")))


def console_snapshot_v1(req):
    since = req.get("since_activity", {})
    if not isinstance(since, dict) or len(since) > 4096 or any(
            not isinstance(key, str) or not PANE.fullmatch(key) or not isinstance(token, str)
            or not re.fullmatch(r"[0-9a-f]{64}", token) for key, token in since.items()):
        raise ValueError("Invalid since_activity")
    try:
        fields = (CONSOLE_FIELDS.replace("#{pane_current_path}", "#{?" + TMUX_PATH_CONTROL + ",,#{pane_current_path}}")
                  .replace("#{window_name}", "#{?" + TMUX_NAME_CONTROL + ",,#{window_name}}")
                  .replace("#{pane_current_command}", "#{?#{m/r:[[:cntrl:]],#{pane_current_command}},,#{pane_current_command}}"))
        fields += "\t" + TMUX_PATH_CONTROL + "\t" + TMUX_NAME_CONTROL
        fields += "\t#{cursor_y}/#{pane_height}\t" + OPEN_TAG
        result = tmux("list-panes", "-a", "-F", fields, check=False)
    except (OSError, ValueError, subprocess.SubprocessError):
        return dict(ok=False, panes=None, pane_sample="unknown", process_sample="unknown")
    if result.returncode and not any(text in result.stderr for text in ("no server running", "No such file or directory")):
        return dict(ok=False, panes=None, pane_sample="unknown", process_sample="unknown")
    rows = []
    process_status, pane_status = "ok", "ok"
    processes, children = process_sample() if result.stdout else ({}, {})
    if processes is None:
        process_status = "unknown"
    now = time.time()
    for line in result.stdout.splitlines():
        row = line.split("\t")
        if is_view(row[0]):
            continue
        if len(row) != 14:
            pane_status = "partial"
            continue
        group, win, index, key, dead, name, path, cmd, active, activity, bad_path, bad_name, grid, token = row
        if not SESSION.fullmatch(group):
            continue
        if not (PANE.fullmatch(key) and win.isascii() and win.isdigit() and index.isascii() and index.isdigit()
                and dead in ("0", "1") and active in ("0", "1")):
            pane_status = "partial"
            continue
        if bad_path != "0" or not path.startswith("/"):
            # A retained exited pane has no foreground process or current directory.
            # Only a live pane with a missing path makes project discovery uncertain.
            if dead == "0":
                pane_status = "partial"
            path = ""
        pane_pid = int(key.split(":")[2])
        activity = int(activity) if activity.isascii() and activity.isdigit() else None
        age = max(0.0, now - activity) if activity is not None else None
        item = dict(target=f"{group}:{win}.{index}", task_id="tmux:" + key, key=key, session=group, window=int(win),
                    pane=int(index), name=name if bad_name == "0" else "", command=cmd, path=path,
                    active=active == "1", activity_age_seconds=age, pane_pid=pane_pid, pane_dead=dead == "1",
                    pane_lstart=None, fg_pid=None, fg_lstart=None, exec_comm=None, has_children=None,
                    activity_token=None, activity_unchanged=False, confidence="unknown", wait_kind="",
                    state="unknown", state_source="unknown")
        if re.fullmatch(r"[0-9a-f]{32}", token):
            item["window_token"] = token
        rows.append(item)
        if processes is None or item["pane_dead"]:
            continue
        sample = foreground_observation(pane_pid, processes, children)
        if sample is None:
            process_status = "partial"
            continue
        pane, leader, foreground, members = sample
        # tmux exposes activity in seconds. A token from a recently active pane
        # cannot suppress a capture while more changes can share that second.
        stable = activity is not None and activity < int(now) - 1
        token = hashlib.sha256(json.dumps([row, members, stable], separators=(",", ":")).encode()).hexdigest()
        idle = foreground[4].removeprefix("-") in SHELL_COMMANDS and leader == pane_pid and len(members) == 1
        unchanged = stable and since.get(key) == token
        item.update(pane_lstart=pane[3], fg_pid=leader, fg_lstart=foreground[3], exec_comm=foreground[4],
                    has_children=len(members) > 1, activity_token=token, activity_unchanged=unchanged,
                    confidence="observed", state="idle" if idle else "running", state_source="process")
        if idle or unchanged:
            continue
        codex = cmd == "codex" or any(p[1] == leader and p[4] == "codex" for _, p in members)
        flags = ("-p",) if codex else ("-p", "-J")
        try:
            capture = tmux("capture-pane", *flags, "-t", key.split(":")[1], check=False)
        except (OSError, ValueError, subprocess.SubprocessError):
            capture = None
        if capture is None or capture.returncode:
            item.update(state="unknown", confidence="unknown", activity_token=None, state_source="unknown")
            continue
        cursor = None
        if codex:
            cursor = -1
            position = re.fullmatch(r"([0-9]{1,6})/([0-9]{1,6})", grid)
            if position and int(position[1]) < int(position[2]):
                cursor = int(position[2]) - int(position[1]) - 1
        agy = cmd in ("agy", "antigravity") or foreground[4] in ("agy", "antigravity")
        wait = screen_wait_kind(capture.stdout, cursor_from_bottom=cursor, agy=agy)
        if wait is None:
            item.update(state="unknown", confidence="unknown", state_source="screen", activity_token=None)
        elif wait:
            item.update(state="waiting_input" if wait == "prompt" else "waiting",
                        state_source="screen", confidence="inferred", wait_kind=wait)
    response = console_events(rows, include_text=False)
    return dict(response, ok=pane_status == process_status == "ok", pane_sample=pane_status, process_sample=process_status)


def validate_request(req):
    if not isinstance(req, dict):
        raise ValueError("Request must be a JSON object")
    version = req.get("protocol_version", PROTOCOL_VERSION)
    if type(version) is not int or version != PROTOCOL_VERSION:
        raise ValueError("Unsupported protocol_version; expected 1")


def dispatch(req):
    validate_request(req)
    result = request_action(req)
    return dict(result, protocol_version=PROTOCOL_VERSION) if "protocol_version" in req else result


def request_action(req):
    action = req["action"]
    if action == "describe":
        features = ["receipts.cursor", "console_snapshot.instances", "console_snapshot.since_activity",
                    "console_snapshot.scrollback", "open.named-window", "close-window.guarded",
                    "close-session.guarded", "close-session.verified-links", "receipts.continued",
                    "receipts.nonempty-turn", "receipts.foreground-turn", "hooks.claude", "hooks.agy"]
        minor = _private_view_minor()
        if minor:
            features.extend(["host-attach.active-pane", "host-attach.plain"])
        if minor >= 4:
            features.append("host-attach.hyperlinks")
        return dict(protocol_version=PROTOCOL_VERSION, features=features,
                    actions=["describe", "receipts", "console_snapshot", "snapshot", "focused", "open",
                             "close_window", "close_session", "receipt_activity", "read", "emit"],
                    receipts=dict(max_limit=RECEIPT_LIMIT, id_scheme="sha256-json-array-v1",
                                  id_fields={"emit": ["source", "id"],
                                             "agent_signal": ["source", "agent", "sid", "event"]}))
    if action == "receipts":
        return receipts(req)
    if action == "receipt_activity":
        return receipt_activity(req)
    if action == "console_snapshot":
        if "scrollback" in req:
            return scrollback_snapshot(req)
        return console_snapshot_v1(req) if "protocol_version" in req else console_snapshot()
    if action == "snapshot":
        live = panes()
        keys = {p["key"] for p in live}
        events = [e for e in inbox() if e["state"] != "waiting" or not e["pane"] or e["pane"] in keys]
        return {"events": events, "panes": live}
    if action == "focused":
        view = view_name(req["client"], req["session"])
        result = tmux("display-message", "-p", "-t", "="+view+":",
                      "#{session_name} #{session_attached} #{pid}:#{pane_id}:#{pane_pid}", check=False)
        fields = result.stdout.strip().split()
        if len(fields) == 3 and fields[0] == view and fields[1].isdigit() and int(fields[1]) > 0:
            row = next((p for p in panes() if p["session"] == req["session"] and p["key"] == fields[2]), None)
            return {"pane": row}
        return {"pane": None}
    if action == "open":
        return open_project(req)
    if action == "close_window":
        return close_window(req)
    if action == "close_session":
        return close_session(req)
    if action == "read":
        with database() as db:
            db.execute("UPDATE events SET seen=1 WHERE id=? AND state='complete'", (req["id"],))
        return {}
    if action == "emit":
        return emit(req)
    raise ValueError("Unknown request")


TERMINAL_SCRIPT = """on run argv
    set theCommand to item 1 of argv
    set identifier to item 2 of argv
    tell application "Terminal"
        activate
        if (count of argv) > 2 then
            repeat with w in windows
                repeat with t in tabs of w
                    if (tty of t is in (items 3 thru -1 of argv)) and busy of t then
                        set selected tab of w to t
                        set index of w to 1
                        return
                    end if
                end repeat
            end repeat
        end if
        set t to do script theCommand
        if identifier is not "" then set custom title of t to identifier
    end tell
end run"""


def terminal(command, title="", ttys=()):
    subprocess.run(["/usr/bin/osascript", "-", command, title, *ttys], input=TERMINAL_SCRIPT,
                   text=True, check=True, timeout=60, stdout=subprocess.DEVNULL)


def attached_ttys(view, client, group):
    result = subprocess.run(["/bin/ps", "-axo", "tty=,command="], text=True, capture_output=True, timeout=4)
    found = []
    for line in result.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2 or not re.fullmatch(r"ttys[0-9]+", parts[0]):
            continue
        args = parts[1].split()
        is_local = "attach-session" in args and "="+view in args
        is_remote = "host-attach" in args and client in args and group in args
        if is_local or is_remote:
            found.append("/dev/"+parts[0])
    return found


def wezterm(command, view, ttys):
    binary = shutil.which("wezterm") or "/Applications/WezTerm.app/Contents/MacOS/wezterm"
    if not Path(binary).is_file():
        raise ValueError("Install WezTerm or choose terminal in settings")
    cli = [binary, "cli"]
    listed = subprocess.run(cli + ["list", "--format", "json"], text=True, capture_output=True, timeout=5)
    if listed.returncode == 0:
        for pane in json.loads(listed.stdout):
            # tmux sets this title on the dedicated client session below.
            if pane.get("tty_name") in ttys:
                subprocess.run(cli + ["activate-pane", "--pane-id", str(pane["pane_id"])], check=True, timeout=5)
                subprocess.run(["/usr/bin/open", "-a", "WezTerm"], check=True, timeout=5)
                return
        subprocess.run(cli + ["spawn", "--", *command], check=True, stdout=subprocess.DEVNULL, timeout=8)
        subprocess.run(["/usr/bin/open", "-a", "WezTerm"], check=True, timeout=5)
    else:
        subprocess.Popen([binary, "start", "--", *command], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def terminal_action(req):
    prefix = shlex.join([sys.executable, str(Path(__file__).resolve())])
    if req["action"] == "terminal":
        client, group, key = req["client"], req["session"], req["key"]
        title = view_name(client, group)
        if not PANE.fullmatch(key):
            raise ValueError("Invalid pane identity")
        ttys = attached_ttys(title, client, group)
        preferred = config().get("terminal", "terminal")
        if preferred == "wezterm":
            wezterm([sys.executable, str(Path(__file__).resolve()), "attach", client, group, key], title, ttys)
        elif preferred == "terminal":
            terminal(prefix+" attach "+shlex.join([client, group, key]), title, ttys)
        else:
            raise ValueError("Use terminal or wezterm in settings")
    else:
        with tempfile.TemporaryDirectory(prefix="panebell-unlock-") as tmp:
            status = Path(tmp) / "status"
            terminal(prefix+" unlock; echo $? > "+shlex.quote(str(status)))
            for _ in range(480):
                if status.exists() and status.read_text().strip():
                    if status.read_text().strip() != "0":
                        raise ValueError("SSH login did not succeed")
                    break
                time.sleep(0.25)
            else:
                raise ValueError("SSH login timed out")
    return {}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("connection", help="Read the effective Mac connection settings")
    for name in ("request", "serve", "codex-notify", "claude-hook", "agy-hook", "attach", "host-attach", "unlock"):
        p = sub.add_parser(name)
        if name == "codex-notify":
            p.add_argument("--forward", default="", help="JSON argv of an existing notify command to chain")
            p.add_argument("notification")
        if name in ("attach", "host-attach"):
            for key in ("client", "session", "pane"):
                p.add_argument(key)
        if name == "host-attach":
            p.add_argument("--active-pane", action="store_true", help="Keep pane selection local to this client")
            p.add_argument("--plain", action="store_true", help="Hide the private status line and pass prefix keys through")
            p.add_argument("--hyperlinks", action="store_true", help="Receive OSC 8 links in a compatible private terminal")
    signal = sub.add_parser("signal", help="Publish an interactive agent state from its tmux pane")
    signal.add_argument("agent")
    signal.add_argument("session_id")
    signal.add_argument("state", choices=SIGNAL_STATES)
    signal.add_argument("event", help="Stable event ID for retries")
    sub.add_parser("signals", help="Inspect the current text-free agent states")
    pi = sub.add_parser("install-pi", help="Enable the local Pi extension for interactive tmux sessions")
    pi.add_argument("--dry-run", action="store_true")
    cc = sub.add_parser("install-claude", help="Merge observe-only Claude Code hooks without running setup")
    cc.add_argument("--dry-run", action="store_true")
    oc = sub.add_parser("install-opencode", help="Enable OpenCode 2 (or use --legacy for OpenCode 1)")
    oc.add_argument("--legacy", action="store_true")
    oc.add_argument("--dry-run", action="store_true")
    apps = sub.add_parser("enable-apps", help="Opt into read-only DSH or T3 Code events from now on")
    apps.add_argument("agents", nargs="+", choices=("dsh", "t3code"))
    apps.add_argument("--dry-run", action="store_true")
    sub.add_parser("app-events", help="Inspect enabled, text-free local app events")
    p = sub.add_parser("emit", help="Publish a transition on the project host")
    p.add_argument("state", choices=["waiting", "complete", "clear"])
    p.add_argument("id")
    for key in ("name", "summary", "session", "path"):
        p.add_argument("--"+key, default="")
    sp = sub.add_parser("setup", help="Scan active tmux sessions and merge Claude Code / Codex settings")
    sp.add_argument("--config", default="")
    sp.add_argument("--helper-path", default="")
    sp.add_argument("--ssh-host", default=None)
    sp.add_argument("--host-only", action="store_true")
    sp.add_argument("--check-connection", action="store_true", help="Validate destination settings without connecting")
    sp.add_argument("--claude", dest="claude", action="store_true", default=None)
    sp.add_argument("--no-claude", dest="claude", action="store_false")
    sp.add_argument("--codex", dest="codex", action="store_true", default=None)
    sp.add_argument("--no-codex", dest="codex", action="store_false")
    sp.add_argument("--claude-settings", default="")
    sp.add_argument("--codex-config", default="")
    sp.add_argument("--dry-run", action="store_true")
    sp.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.cmd == "connection":
        settings = config()
        keys = ("ssh_host", "dashboard", "helpers", "notification_sound",
                "excluded_project_ids", "excluded_notice_prefixes")
        print(json.dumps({key: settings[key] for key in keys if key in settings}))
        return
    if args.cmd == "enable-apps":
        print(json.dumps(enable_apps(args.agents, args.dry_run)))
        return
    if args.cmd == "app-events":
        print(json.dumps({"app_activity_v1": app_activity()}))
        return
    if args.cmd == "install-claude":
        print(json.dumps(install_claude(args.dry_run)))
        return
    if args.cmd == "install-opencode":
        print(json.dumps(install_opencode(args.legacy, args.dry_run)))
        return
    if args.cmd == "install-pi":
        print(json.dumps(install_pi(args.dry_run)))
        return
    if args.cmd == "signal":
        agent_signal(args.agent, args.session_id, args.state, args.event)
        return
    if args.cmd == "signals":
        print(json.dumps({"agent_signals_v1": agent_signals()}))
        return
    if args.cmd == "setup":
        if args.check_connection:
            setup_inputs(args)
            return
        rep = run_setup(args)
        print(json.dumps(rep, ensure_ascii=False) if args.json else format_setup_summary(rep))
        return
    if args.cmd == "emit":
        event = current_location()
        event.update({k:v for k,v in vars(args).items() if v and k != "cmd"})
        emit(event)
        return
    if args.cmd == "claude-hook":
        try:
            claude_hook(json.load(sys.stdin))
        except (ValueError, RecursionError):
            pass
        return
    if args.cmd == "agy-hook":
        result = {"decision": ""}
        try:
            result = agy_hook(json.loads(sys.stdin.read(1_048_577)))
        except (OSError, ValueError, RecursionError, sqlite3.Error, subprocess.SubprocessError):
            pass
        print(json.dumps(result))
        return
    if args.cmd == "codex-notify":
        forward_argv = None
        if args.forward:
            forward_argv = json.loads(args.forward)
            if not isinstance(forward_argv, list) or not forward_argv or not all(isinstance(x, str) and x for x in forward_argv):
                raise ValueError("Invalid --forward command list")
        try:
            event = json.loads(args.notification)
        except json.JSONDecodeError:
            event = {}
        if (
            isinstance(event, dict)
            and event.get("type") == "agent-turn-complete"
            and event.get("last-assistant-message")
            and event.get("thread-id")
            and event.get("turn-id")
        ):
            location = current_location()
            # A closed pane can still deliver its explicit terminal notification.
            if location or (os.environ.get("TMUX") and os.environ.get("TMUX_PANE")):
                emit(dict(location, state="complete", id="codex:"+event["thread-id"]+":"+event["turn-id"],
                          name=Path(event.get("cwd") or ".").name or "Codex", summary=event["last-assistant-message"][:4000]))
        if forward_argv:
            res = subprocess.run([*forward_argv, args.notification], check=False)
            if res.returncode:
                sys.exit(res.returncode)
        return
    if args.cmd == "host-attach":
        return attach(args.client, args.session, args.pane, active_pane=args.active_pane, plain=args.plain,
                      hyperlinks=args.hyperlinks)
    settings = config() if args.cmd in ("attach","request","unlock") else {}
    alias = host(settings)
    ssh = SSH + ["-o", "ControlMaster=auto", "-o", "ControlPersist=120", "-o", "ControlPath=~/.ssh/pb-%C"]
    if args.cmd == "unlock":
        if alias:
            os.execv(ssh[0], ssh+[alias, "true"])
        return
    if args.cmd == "attach":
        if alias:
            view_name(args.client, args.session)
            if not PANE.fullmatch(args.pane):
                raise ValueError("Invalid pane identity")
            os.execv(ssh[0], ssh+["-t", alias, remote_command(settings)+" host-attach "+shlex.join([args.client,args.session,args.pane])])
        return attach(args.client, args.session, args.pane)
    req = json.load(sys.stdin)
    if args.cmd == "request":
        validate_request(req)
    if args.cmd == "request" and req.get("action") in ("finder", "editor"):
        path = req["path"]
        if req["action"] == "finder":
            if alias:
                raise ValueError("Finder needs a local or mounted project directory")
            subprocess.run(["/usr/bin/open", str(directory(path))], check=True)
        else:
            code = shutil.which("code") or "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
            if alias and not path.startswith("/"):
                raise ValueError("Choose a live pane or use an absolute remote directory for VS Code")
            command = [code, "--remote", "ssh-remote+" + alias, path] if alias else [code, str(directory(path))]
            subprocess.run(command, check=True, timeout=15, stdout=subprocess.DEVNULL)
        print("{}")
        return
    if args.cmd == "request" and req.get("action") in ("terminal", "terminal-unlock"):
        print(json.dumps(terminal_action(req)))
        return
    if alias:
        result = subprocess.run(ssh + ["-o", "BatchMode=yes", alias, remote_command(settings)+" serve"],
                                input=json.dumps(req), text=True, timeout=20, capture_output=True)
        if result.returncode:
            print(result.stderr.strip() or "SSH request failed", file=sys.stderr)
        else:
            print(result.stdout.strip())
        sys.exit(result.returncode)
    print(json.dumps(dispatch(req), ensure_ascii=False))


if __name__ == "__main__":
    os.umask(0o077)
    ensure_tool_path()
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error, subprocess.SubprocessError) as error:
        sys.exit(str(error))
