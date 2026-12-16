"""Return exact trial reply keys superseded by input in their original conversation."""
from contextlib import closing
from datetime import datetime
import json
from pathlib import Path
import sqlite3
import sys
from uuid import UUID


def reverse_lines(stream):
    """Read complete JSONL records newest first, including across block boundaries."""
    offset = stream.seek(0, 2)
    pieces = []
    while offset:
        size = min(offset, 65536)
        offset -= size
        stream.seek(offset)
        lines = stream.read(size).split(b"\n")
        pieces.append(lines.pop())
        if lines:
            yield b"".join(reversed(pieces))
            pieces = [lines[0]]
            yield from reversed(lines[1:])
    if pieces:
        yield b"".join(reversed(pieces))


def superseded(path, tool, turn, stamp):
    later_input = False
    with path.open("rb") as stream:
        for line in reverse_lines(stream):
            if not any(marker in line for marker in (b'"task_complete"', b'"user_message"', b'"USER_INPUT"', b'"PLANNER_RESPONSE"')):
                continue
            try:
                row = json.loads(line)
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(row, dict):
                continue
            if tool == "agy":
                # Step indices and the transcript directory identify the original AGY reply.
                if row.get("type") == "USER_INPUT" and row.get("source") == "USER_EXPLICIT":
                    return int(row["step_index"]) > int(turn)
                if str(row.get("step_index")) == turn:
                    return False
                continue
            event = row.get("payload")
            if row.get("type") != "event_msg" or not isinstance(event, dict):
                continue
            kind = event.get("type")
            if kind == "task_complete" and event.get("turn_id") == turn:
                return later_input
            if kind == "user_message":
                later_input = True
                at = datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00")).timestamp()
                if at > stamp:
                    return True
            if kind == "task_complete" and not later_input:
                at = datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00")).timestamp()
                # A later completed turn also proves the conversation continued.
                return at > stamp
    return False


def handled_replies(stamps, home):
    # The rollout path below is canonical. Resolve an aliased home (e.g. /var
    # on macOS) too, while keeping the sessions directory boundary intact.
    home = home.resolve()
    handled = []
    for key, stamp in stamps.items():
        try:
            tool, sid, turn = key.removeprefix("reply/").split(":", 2)
            if not key.startswith("reply/") or str(UUID(sid)) != sid:
                continue
            if tool == "codex":
                root = home / ".codex"
                with closing(sqlite3.connect((root / "state_5.sqlite").as_uri() + "?mode=ro", uri=True)) as db:
                    row = db.execute("SELECT rollout_path FROM threads WHERE id=?", (sid,)).fetchone()
                if not row:
                    continue
                path = Path(row[0]).resolve()
                if not path.is_relative_to(root / "sessions"):
                    continue
            elif tool == "agy":
                path = home / ".gemini/antigravity-cli/brain" / sid / ".system_generated/logs/transcript.jsonl"
            else:
                continue
            if superseded(path, tool, turn, stamp):
                handled.append(key)
        except (KeyError, OSError, ValueError, TypeError, sqlite3.Error):
            continue  # Missing or ambiguous evidence leaves the notice unread.
    return handled


if __name__ == "__main__":
    print(json.dumps(handled_replies(json.load(sys.stdin), Path.home())))
