import json
from pathlib import Path
import runpy
import sqlite3
import tempfile
import unittest
from uuid import uuid4


SOURCE = Path(__file__).resolve().parents[1] / "host/remote_reply_activity.py"
handled = runpy.run_path(str(SOURCE))["handled_replies"]


class ReplyActivityTests(unittest.TestCase):
    def test_aliased_home_still_requires_a_rollout_inside_sessions(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            home = base / "home"
            sessions = home / ".codex/sessions"
            sessions.mkdir(parents=True)
            alias = base / "alias"
            alias.symlink_to(home, target_is_directory=True)
            inside, outside = str(uuid4()), str(uuid4())
            later = json.dumps({"type": "event_msg", "timestamp": "1970-01-01T00:00:11Z",
                                "payload": {"type": "user_message"}}) + "\n"
            (sessions / inside).write_text(later)
            (base / "external").write_text(later)
            (sessions / outside).symlink_to(base / "external")
            with sqlite3.connect(home / ".codex/state_5.sqlite") as db:
                db.execute("CREATE TABLE threads(id TEXT, rollout_path TEXT)")
                for sid in (inside, outside):
                    db.execute("INSERT INTO threads VALUES (?,?)", (sid, str(sessions / sid)))
            keys = [f"reply/codex:{sid}:one" for sid in (inside, outside)]
            self.assertEqual(handled(dict.fromkeys(keys, 10), alias), keys[:1])

    def test_codex_input_is_scoped_to_conversation_and_turn(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            root = home / ".codex"
            sessions = root / "sessions"
            sessions.mkdir(parents=True)
            first, second = str(uuid4()), str(uuid4())
            with sqlite3.connect(root / "state_5.sqlite") as db:
                db.execute("CREATE TABLE threads(id TEXT, rollout_path TEXT)")
                for sid in (first, second):
                    db.execute("INSERT INTO threads VALUES (?,?)", (sid, str(sessions / sid)))

            def event(kind, t, **extra):
                return json.dumps({"type": "event_msg", "timestamp": f"1970-01-01T00:00:{t:02d}Z",
                                   "payload": {"type": kind, **extra}}) + "\n"

            done = event("task_complete", 10, turn_id="one")
            acted = event("user_message", 11) + event("token_count", 12, padding="z" * 130000)
            (sessions / first).write_text(done + acted)
            (sessions / second).write_text(done + event("token_count", 19))
            keys = [f"reply/codex:{sid}:one" for sid in (first, second)]
            # The callback may be stamped after the user already sent the next message.
            self.assertEqual(handled(dict.fromkeys(keys, 15), home), keys[:1])
            with (sessions / first).open("a") as stream:
                stream.write(event("task_complete", 20, turn_id="two"))
            new = f"reply/codex:{first}:two"
            self.assertEqual(handled({keys[0]: 15, new: 20, keys[1]: 10}, home), keys[:1])

    def test_agy_only_explicit_input_after_the_reply(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            sid = str(uuid4())
            path = home / ".gemini/antigravity-cli/brain" / sid / ".system_generated/logs/transcript.jsonl"
            path.parent.mkdir(parents=True)
            key = f"reply/agy:{sid}:20"
            rows = [{"type": "USER_INPUT", "source": "USER_EXPLICIT", "step_index": 10},
                    {"type": "PLANNER_RESPONSE", "source": "MODEL", "step_index": 20},
                    {"type": "SYSTEM_MESSAGE", "source": "SYSTEM", "step_index": 21}]
            path.write_text("".join(json.dumps(row) + "\n" for row in rows))
            self.assertEqual(handled({key: 100}, home), [])
            with path.open("a") as stream:
                stream.write(json.dumps(dict(rows[0], step_index=22)) + "\n")
            self.assertEqual(handled({key: 100, f"reply/agy:{uuid4()}:20": 100}, home), [key])
