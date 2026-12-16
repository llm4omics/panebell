import importlib.util
import json
from pathlib import Path
import runpy
import shlex
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "helpers/pb-terminal"
REMOTE_TMUX_CTL = ROOT / "host/remote_tmux_ctl.py"


def load_remote_tmux_ctl():
    spec = importlib.util.spec_from_file_location("remote_tmux_ctl_mod", REMOTE_TMUX_CTL)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ConsoleProtocolTests(unittest.TestCase):
    def setUp(self):
        self.pb = runpy.run_path(str(ROOT / "panebell.py"))["dispatch"].__globals__
        self.stamp = "Fri Jan  2 12:34:56 2026"
        self.processes = "\n".join([
            f"11 1 11 11 {self.stamp} /bin/bash",
            f"12 1 12 31 {self.stamp} -zsh",
            f"31 12 31 31 {self.stamp} /usr/bin/claude",
            f"32 31 31 31 {self.stamp} child",
            f"13 1 13 13 {self.stamp} codex",
            f"16 1 16 16 {self.stamp} /bin/bash",
            f"36 16 36 16 {self.stamp} background-helper",
        ])
        self.activity = 95
        self.screen = "Private screen body\nAllow creation of this file?\n1. Yes, allow\n2. No, deny\n"
        self.capture = []

    def mux(self, *args, check=True):
        if args[0] == "list-panes":
            rows = ["\t".join(map(str, ("paper", 0, i, f"42:%{i}:{10+i}", dead, "Paper", "/paper",
                                       cmd, 1, self.activity)))
                    for i, dead, cmd in [(1, 0, "bash"), (2, 0, "claude"), (3, 0, "codex"),
                                         (4, 1, "bash"), (5, 0, "bash"), (6, 0, "bash")]]
            if "[:cntrl:]" in args[-1]:
                rows = [row + "\t0\t0\t" + getattr(self, "grid", "0/24") + "\t" for row in rows]
            return subprocess.CompletedProcess(args, 0, "\n".join(rows), "")
        if args[0] == "capture-pane":
            self.capture.append(args[-1])
            text = self.screen if args[-1] == "%2" else "Private screen body\nFinished draft.\n"
            if args[-1] == "%3" and hasattr(self, "draft"):
                text = self.draft
            return subprocess.CompletedProcess(args, 0, text, "")
        raise AssertionError(args)

    def snapshot(self, *, now=100, protocol=True, **fields):
        processes = subprocess.CompletedProcess(["ps"], 0, self.processes, "")
        with patch.dict(self.pb, tmux=self.mux, inbox=lambda: [], agent_signals=lambda: [], app_activity=lambda: None), \
             patch.object(self.pb["time"], "time", return_value=now), \
             patch.object(subprocess, "run", return_value=processes) as sample:
            version = {"protocol_version": 1} if protocol else {}
            packet = self.pb["dispatch"](dict(action="console_snapshot", **version, **fields))
        if protocol and packet["panes"] is not None:
            sample.assert_called_once()
            self.assertEqual(sample.call_args.kwargs["env"]["LC_ALL"], "C")
            self.assertIn("pid=,ppid=,pgid=,tpgid=,lstart=,comm=", sample.call_args.args[0])
        return packet

    def test_v1_uses_foreground_processes_and_omits_screen_text(self):
        packet = self.snapshot()
        self.assertEqual(packet["protocol_version"], 1)
        by_id = {row["pane"]: row for row in packet["panes"]}
        self.assertEqual([by_id[i]["state"] for i in range(1, 7)],
                         ["idle", "waiting", "unknown", "unknown", "unknown", "running"])
        self.assertEqual((by_id[2]["pane_pid"], by_id[2]["fg_pid"], by_id[2]["exec_comm"]), (12, 31, "claude"))
        self.assertEqual((by_id[2]["pane_lstart"], by_id[2]["fg_lstart"]), (" ".join(self.stamp.split()),) * 2)
        self.assertTrue(by_id[2]["has_children"])
        self.assertTrue(by_id[4]["pane_dead"])
        self.assertEqual((by_id[2]["wait_kind"], by_id[2]["confidence"]), ("approval", "inferred"))
        self.assertNotIn("Private screen body", json.dumps(packet))
        legacy = self.snapshot(protocol=False)
        self.assertNotIn("protocol_version", legacy)
        self.assertIn("Private screen body", json.dumps(legacy))

    def test_exited_pane_without_cwd_does_not_hide_live_siblings(self):
        original = self.mux
        missing = 4

        def without_path(*args, **kwargs):
            result = original(*args, **kwargs)
            if args[0] == "list-panes":
                rows = result.stdout.splitlines()
                rows[missing - 1] = rows[missing - 1].replace("/paper", "")
                # The shared fixture also has a deliberately unobservable live PID.
                del rows[4]
                result.stdout = "\n".join(rows)
            return result

        self.mux = without_path
        snapshot = self.snapshot()
        self.assertTrue(snapshot["ok"])
        self.assertEqual(snapshot["pane_sample"], "ok")
        self.assertTrue(snapshot["panes"][3]["pane_dead"])
        self.assertEqual(snapshot["panes"][3]["state"], "unknown")
        self.assertEqual(snapshot["panes"][0]["state"], "idle")
        missing = 1
        self.assertEqual(self.snapshot()["pane_sample"], "partial")

    def test_activity_caches_stable_observations_but_checks_same_second_and_changed_process(self):
        def cursors(packet):
            return {row["key"]: row["activity_token"] for row in packet["panes"] if row["activity_token"]}
        stable = cursors(self.snapshot())
        self.capture.clear()
        repeated = self.snapshot(since_activity=stable)
        self.assertNotIn("%2", self.capture)
        self.assertTrue(repeated["panes"][1]["activity_unchanged"])
        self.processes = self.processes.replace("/usr/bin/claude", "/usr/bin/codex")
        self.assertEqual(self.snapshot(since_activity=stable)["panes"][1]["exec_comm"], "codex")
        self.assertIn("%2", self.capture)
        self.activity = 100
        fresh = cursors(self.snapshot())
        self.capture.clear()
        self.screen = "Question 1/2: Choose mode\n1. Fast\n2. Strict\n"
        row = self.snapshot(since_activity=fresh)["panes"][1]
        self.assertIn("%2", self.capture)
        self.assertEqual(row["wait_kind"], "question")

    def test_sampling_failure_is_unknown_and_screen_cannot_report_completion(self):
        with patch.dict(self.pb, tmux=lambda *args, **kwargs:
                        subprocess.CompletedProcess(args, 1, "", "fixture connection failure")):
            result = self.pb["dispatch"]({"action": "console_snapshot", "protocol_version": 1})
        self.assertFalse(result["ok"])
        self.assertEqual(result["pane_sample"], "unknown")
        self.assertIsNone(result["panes"])
        self.processes = ""
        result = self.snapshot()
        self.assertEqual(result["process_sample"], "unknown")
        self.assertEqual({row["state"] for row in result["panes"]}, {"unknown"})

    def test_describe_offers_opt_in_only_for_supported_tmux_and_versioned_actions_reply_v1(self):
        with patch.dict(self.pb, panes=lambda: [], inbox=lambda: []):
            self.assertEqual(self.pb["dispatch"](dict(action="snapshot")), dict(events=[], panes=[]))
            self.assertEqual(self.pb["dispatch"](dict(action="snapshot", protocol_version=1)),
                             dict(events=[], panes=[], protocol_version=1))
        for version, supported in [("3.1", False), ("3.2", True), ("3.3a", True), ("3.4", True),
                                   ("3.5a", True), ("3.7", True), ("3.7b", True),
                                   ("3.8", False), ("next-3.7", False)]:
            with self.subTest(version=version), patch.dict(self.pb, tmux=lambda *args, **kwargs:
                    subprocess.CompletedProcess(args, 0, "tmux " + version, "")):
                features = self.pb["dispatch"](dict(action="describe"))["features"]
                self.assertIn("console_snapshot.instances", features)
                self.assertIn("console_snapshot.since_activity", features)
                self.assertEqual("host-attach.active-pane" in features, supported)
                self.assertEqual("host-attach.plain" in features, supported)
                self.assertEqual("host-attach.hyperlinks" in features, version in ("3.4", "3.5a", "3.7", "3.7b"))

    def test_explicit_scrollback_keeps_default_status_text_free_and_rechecks_instance(self):
        req = dict(action="console_snapshot", protocol_version=1,
                   scrollback=dict(key="42:%2:12", pane_lstart="Fri Jan 2 12:34:56 2026", limit=15))
        calls = []

        def mux(*args, check=True):
            calls.append(args)
            if args[0] == "display-message":
                return subprocess.CompletedProcess(args, 0, "42:%2:12 0 80 24 33 0\n", "")
            self.assertEqual(args, ("capture-pane", "-p", "-J", "-S", "-15", "-t", "%2"))
            return subprocess.CompletedProcess(args, 0, "云端   \n\x1b\x07plain\u202e\n", "")

        ps = subprocess.CompletedProcess([], 0, self.stamp + "\n", "")
        with patch.dict(self.pb, tmux=mux), patch("subprocess.run", return_value=ps):
            result = self.pb["dispatch"](req)
        self.assertEqual([args[0] for args in calls], ["display-message", "capture-pane", "display-message"])
        self.assertEqual(result, dict(ok=True, protocol_version=1, scrollback=dict(
            key="42:%2:12", pane_lstart=req["scrollback"]["pane_lstart"],
            alternate=False, truncated=True, text="云端\nplain\n")))
        self.assertFalse(any(key in result for key in ("panes", "events", "agent_signals_v1")))
        with patch.dict(self.pb, tmux=mux), patch("subprocess.run", side_effect=[
                ps, subprocess.CompletedProcess([], 0, "different start", "")]):
            with self.assertRaisesRegex(ValueError, "changed"):
                self.pb["dispatch"](req)

    def test_scrollback_rejects_mixed_legacy_malformed_and_stale_requests(self):
        args = dict(key="42:%2:12", pane_lstart="Fri Jan 2 12:34:56 2026", limit=40)
        req = dict(action="console_snapshot", protocol_version=1, scrollback=args)
        invalid = [dict(action="console_snapshot", scrollback=args), dict(req, since_activity={})]
        for key, value in (("key", "42:%2;kill:12"), ("key", "42:%２:12"), ("pane_lstart", ""),
                           ("limit", True), ("limit", 5001), ("limit", 0), ("extra", False)):
            invalid.append(dict(req, scrollback={**args, key: value}))
        with patch.dict(self.pb, tmux=lambda *a, **kw: self.fail("Unexpected command")):
            for bad in invalid:
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    self.pb["dispatch"](bad)
        for status in ("41:%2:12 0 80 24 3 0", "42:%2:12 1 80 24 3 0", "42:%2:13 0 80 24 3 0"):
            with patch.dict(self.pb, tmux=lambda *a: subprocess.CompletedProcess(a, 0, status, "")):
                with self.assertRaisesRegex(ValueError, "unavailable"):
                    self.pb["dispatch"](req)

    def test_scrollback_utf8_limit_and_alternate_screen_change(self):
        req = dict(action="console_snapshot", protocol_version=1,
                   scrollback=dict(key="42:%2:12", pane_lstart="start", limit=5000))
        pane = (80, 24, 12, 0)
        text = "星" * 200000
        def capture(*a, **kw):
            return subprocess.CompletedProcess(a, 0, text, "")
        with patch.dict(self.pb, _history_target=lambda *a: pane, tmux=capture):
            result = self.pb["dispatch"](req)["scrollback"]
            self.assertEqual(result["text"], "星" * (524288 // 3))
            self.assertTrue(result["truncated"])
        targets = iter([pane, (80, 24, 12, 1)])
        with patch.dict(self.pb, _history_target=lambda *a: next(targets), tmux=capture):
            with self.assertRaises(ValueError):
                self.pb["dispatch"](req)

    def test_prompt_is_not_an_interactive_question_or_active_work(self):
        classify = self.pb["screen_wait_kind"]
        self.assertEqual(classify("Finished\n› Improve the summary\n? for shortcuts"), "prompt")
        self.assertEqual(classify("› Ask for another report\ngpt-example · folder"), "prompt")
        self.assertEqual(classify("Finished\n›"), "prompt")
        self.assertEqual(classify("What is next?\nThanks"), "")
        self.assertEqual(classify("› old request\nHere is the report.\n? for shortcuts"), "")
        self.assertEqual(classify("• Working\n› Another prompt\n? for shortcuts"), "")
        self.assertEqual(classify("esc to interrupt\n›"), "")
        self.assertEqual(classify("Question 1/2: Continue?\n1. Later\n2. Now"), "question")
        self.assertEqual(classify("Allow this operation?\n1. Yes\n2. No"), "approval")

    def test_codex_composer_stays_ready_with_custom_and_wrapped_footers(self):
        self.grid = "14/18"
        rule = "─" * 48
        self.draft = f"Finished\n{rule}\n› Unsubmitted text\n{rule}\nStatus item\n← for agents · ? for shortcuts\n"
        packet = self.snapshot()
        row = packet["panes"][2]
        self.assertEqual((row["state"], row["wait_kind"], row["confidence"], row["state_source"]),
                         ("waiting_input", "prompt", "inferred", "screen"))
        self.assertNotIn("Unsubmitted", json.dumps(packet))
        self.assertNotIn("Status item", json.dumps(packet))
        self.grid = "13/18"
        self.draft = f"{rule}\n› First\n  Second\n{rule}\ngpt-example · ~\n· Context 100% left\n \n"
        self.assertEqual(self.snapshot()["panes"][2]["wait_kind"], "prompt")
        self.grid = "17/18"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "unknown")
        self.assertEqual(self.pb["screen_wait_kind"]("› Ask for a report\n← for agents · ? for shortcuts"), "prompt")

    def test_borderless_input_requires_matching_cursor_or_controls(self):
        self.grid = "15/18"
        self.draft = "Finished\n› Ask for another report\n  Example\n  · 5h 70%\n"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "waiting_input")
        self.draft = "◦ Working (7s • esc to interrupt)\n" + self.draft
        self.assertEqual(self.snapshot()["panes"][2]["state"], "running")
        self.draft = "› Example\nReport in progress\nNext row\n"
        self.grid = "17/18"
        row = self.snapshot()["panes"][2]
        self.assertEqual((row["state"], row["confidence"], row["activity_token"]), ("unknown", "unknown", None))
        self.draft = "› Example\nNext row\n◦ Working (7s • esc to interrupt)\n"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "running")

    def test_codex_prose_is_not_live_progress_and_a_resident_process_is_not_a_turn(self):
        self.grid = "15/18"
        self.draft = "Working directory: /paper\nUse esc to interrupt when busy.\n› Draft\n\ncustom\n"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "waiting_input")
        self.draft = "Finished\n› Draft\n" + "  continuation\n" * 9 + "  custom\n  context\n"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "waiting_input")
        self.draft = "No reliable input or progress visible\n"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "unknown")
        self.draft = "• Running check (15s • esc to interrupt)\n"
        self.assertEqual(self.snapshot()["panes"][2]["state"], "running")
        self.draft = "No reliable input or progress visible\n"
        row = self.snapshot()["panes"][2]
        with patch.dict(self.pb, inbox=lambda: [dict(state="waiting", pane=row["key"])],
                        agent_signals=lambda: [], app_activity=lambda: None):
            self.pb["console_events"]([row], include_text=False)
        self.assertEqual((row["state"], row["wait_kind"]), ("waiting", "approval"))

    def test_codex_waiting_controls_and_active_generation_outrank_the_draft(self):
        rule = "━" * 50
        self.grid = "16/20"
        box = f"\n{rule}\n› Draft\n" + "  next\n" * 9 + f"{rule}\nexample\n· note\n"
        for label, expected in (("◦ Working (30s • esc to interrupt)", ""),
                                ("• Reviewing approval request (3s • esc to interrupt)", ""),
                                ("? 1 question · 8s\nshift+← to answer", "question"),
                                ("Allow creation of this file?\n1. Yes\n2. No", "approval"),
                                ("How's the CLI experience so far?\n[1] Good [2] Fine [3] Bad", "survey"),
                                ("Finished", "prompt")):
            self.draft = label + box
            self.assertEqual(self.snapshot()["panes"][2]["wait_kind"], expected, label)
        # Examples in a draft cannot create a real prompt, or suppress a live input.
        self.draft = box.replace("  next\n", "  esc to interrupt\n")
        self.assertEqual(self.snapshot()["panes"][2]["wait_kind"], "prompt")

    def test_command_menu_is_inferred_from_current_controls_without_exposing_text(self):
        self.processes = self.processes.replace("/usr/bin/claude", "/usr/bin/agy")
        self.screen = (
            "Requesting permission for:\n"
            "  printf 'private sample'\n"
            "Run this command?\n"
            "> 1. Yes, run command\n"
            "  2. Yes, and always allow this exact command\n"
            "  3. Yes, and always allow for this workspace\n"
            "  4. No, cancel\n"
            "↑/↓ Navigate · tab details · ctrl+e edit\n"
            "esc to cancel                               accept-edits · example\n"
            "Quota · example 80%\n"
        )
        packet = self.snapshot()
        row = packet["panes"][1]
        self.assertEqual((row["exec_comm"], row["state"], row["wait_kind"]), ("agy", "waiting", "approval"))
        self.assertEqual((row["confidence"], row["state_source"]), ("inferred", "screen"))
        self.assertNotIn("private sample", json.dumps(packet))
        self.assertNotIn("Yes, run command", json.dumps(packet))
        self.assertEqual(packet["panes"][2]["state"], "unknown")
        self.assertFalse(packet["standalone_completions"])
        self.assertFalse(packet["agent_signals_v1"])
        self.activity += 1
        self.screen += "● Ran a command\nWorking\n"
        resumed = self.snapshot(since_activity={row["key"]: row["activity_token"]})["panes"][1]
        self.assertEqual((resumed["state"], resumed["wait_kind"], resumed["state_source"]),
                         ("running", "", "process"))

    def test_command_menu_requires_a_live_choice_not_old_output_or_a_regular_question(self):
        classify = self.pb["screen_wait_kind"]
        options = ["Run this command?", "1. Yes, run command", "› 2. No, cancel"]
        controls = ["↑/↓ Navigate · enter Select", "esc to cancel"]
        menu = "\n".join(options + controls)
        self.assertEqual(classify(menu), "approval")
        self.assertEqual(classify("Working\n" + menu), "approval")
        self.assertEqual(classify("\n".join("│ " + s + " │" for s in options + controls)), "approval")
        for screen in (
            "\n".join(options), "\n".join(controls), "\n".join(options[:2] + controls),
            "Run this command?\n1. Yes\n2. No\n" + "\n".join(controls),
            "Requesting permission for:\nWorking", menu + "\n● Ran checks",
            menu + "\nA result", menu + "\n⠦ Running tests", menu + "\n• Working (esc to interrupt)",
        ):
            with self.subTest(screen=screen):
                self.assertEqual(classify(screen), "")
        self.assertEqual(classify(menu + "\n>"), "prompt")
        self.assertEqual(classify(menu + "\nQuestion 1/2: Choose mode\n1. Fast\n2. Strict"), "question")
        self.assertEqual(classify(menu + "\nHow's the CLI experience so far?\n"
                                  "[1] Good  [2] Fine  [3] Bad  [0] Skip"), "survey")

    def test_multiline_command_choices_keep_their_controls_and_end_at_the_footer(self):
        classify = self.pb["screen_wait_kind"]
        menu = ("Run this command?\n"
                "> 1. Yes, run command\n"
                "  2. Yes, and always allow this action\n"
                "     Applies to the example project only\n"
                "  3. Yes, and always allow for this workspace\n"
                "     A second description\n"
                "  4. No, cancel\n"
                "↑/↓ Navigate · tab details\n"
                "esc to cancel   accept-edits\n"
                "Quota · example")
        self.processes = self.processes.replace("/usr/bin/claude", "/usr/bin/agy")
        self.screen = menu
        packet = self.snapshot()
        row = packet["panes"][1]
        self.assertEqual((row["state"], row["wait_kind"], row["confidence"]), ("waiting", "approval", "inferred"))
        self.assertNotIn("second description", json.dumps(packet))
        self.assertFalse(packet["standalone_completions"])
        self.assertFalse(packet["agent_signals_v1"])
        for current in (menu, menu.replace("↑/↓", "↑ ↓"), menu.replace("Quota ·", "Quota:"),
                        menu.replace("> 1.", "  1.").replace("  3.", "❯ 3."),
                        menu.replace("A second description", "Scope\n    of this\n    action")):
            self.assertEqual(classify(current), "approval")
        for stale in (menu + "\nResult saved", menu + "\nWorking", menu.replace("  4.", "  3."),
                      menu.replace("  3.", "  5."), menu.replace("No, cancel", "Not now"),
                      menu.replace("A second description", "Working"),
                      menu.replace("A second description", "one\ntwo\nthree\nfour\nfive\nsix"),
                      menu.replace("A second description", "› New request"),
                      menu.replace("↑/↓ Navigate", "New response"),
                      menu.replace("Run this command?", "Last turn")):
            self.assertNotEqual(classify(stale), "approval")
        self.assertEqual(classify(menu + "\n>"), "prompt")
        self.assertEqual(classify(menu + "\nQuestion 1/2: Choose mode\n1. Fast\n2. Strict"), "question")

    def test_command_menu_hard_wraps_do_not_cross_a_new_status(self):
        menu = ("Run this\ncommand?\n> 1. Yes, run\n     command\n"
                "  2. Yes, and always allow\n     scope\n     example\n     project\n     only\n"
                "  3. No,\n     cancel\n↑/↓ Navigate · tab\n details · ctrl+e edit\n"
                "esc to cancel\nQuota · example\n84% remaining")
        classify = self.pb["screen_wait_kind"]
        self.assertEqual(classify(menu), "approval")
        self.assertEqual(classify(menu + "\n>"), "prompt")
        self.assertNotEqual(classify(menu, agy=False), "approval")
        for replacement in ("✓ Result saved", "⠦ Running tests", "● Ran a command", "Working", "› New turn"):
            self.assertNotEqual(classify(menu.replace("project", replacement)), "approval")
        partial = "Run this command?\n1. Yes, run command\n2. No, cancel\n↑/↓ Navigate"
        self.assertNotEqual(classify(partial), "approval")
        self.assertNotEqual(classify(partial + "\nQuota · example"), "approval")
        self.assertNotEqual(classify(menu + "\nNew text"), "approval")
        self.assertNotEqual(classify(partial.replace("1. Yes", "→ 1. Yes") + "\n• Working"), "approval")
        self.screen = menu
        self.processes = self.processes.replace("/usr/bin/claude", "/usr/bin/less")
        self.assertEqual(self.snapshot()["panes"][1]["state"], "running")

    def test_session_preview_and_queue_failure_never_fall_back_to_numbered_kills(self):
        request = dict(action="close_session", protocol_version=1, session="paper", key="42:%1:11",
                       window=3, pane_lstart=self.stamp)
        guards = ["42/$1/@7/3/2/1/%1.11.0|/paper/paper", "42/$1/@8/5/2/1/%2.12.0|/paper/paper"]
        rows = [dict(name="Title ; ignore", window_id="@7"), dict(name="Title", window_id="@8")]
        calls = []
        def execute(*args):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, "changed", "")
        with patch.dict(self.pb, tmux=execute,
                        _session_members=lambda *args: ("=paper:", (guards, []), dict(session="paper", windows=rows))):
            report = self.pb["dispatch"](request)["preview"]
            self.assertEqual(calls, [])
            valid = dict(request, confirmed=True, issued_at=report["issued_at"], preview_id=report["preview_id"])
            for change in (dict(confirmed=1), dict(session="paper__mac"), dict(session="paper:1"),
                           dict(issued_at=1), dict(window=False), dict(preview_id="f"*64)):
                with self.assertRaises(ValueError):
                    self.pb["dispatch"](dict(valid, **change))
            self.assertEqual(calls, [])
            with self.assertRaises(ValueError):
                self.pb["dispatch"](valid)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:4], ("if-shell", "-F", "-t", "=paper:"))
            self.assertIn("#{W:", calls[0][4])
            self.assertIn("#{pane_current_command}", calls[0][4])
            self.assertIn("kill-window -t @7 ; kill-window -t @8", calls[0][-2])
            self.assertNotIn("ignore", str(calls))
            guards.pop()
            with self.assertRaises(ValueError):
                self.pb["dispatch"](valid)
            self.assertEqual(len(calls), 1)

    def test_close_requires_an_exact_recent_preview_and_rechecks_the_server_queue(self):
        request = dict(action="close_window", protocol_version=1, session="paper", key="42:%1:11",
                       window=3, pane_lstart=self.stamp)
        guard = "42/$1/@7/3/2/1/%1.11.0|/paper/paper"
        row = dict(name="Report; echo hidden", window_id="@7", panes=[{"key": request["key"]}])
        with patch.dict(self.pb, _close_members=lambda *args: ("=paper:3", guard, row)), \
             patch.object(self.pb["time"], "time", return_value=400), \
             patch.dict(self.pb, tmux=lambda *args: self.fail("preview cannot change a window")):
            report = self.pb["dispatch"](request)["preview"]
            valid = dict(request, confirmed=True, preview_id=report["preview_id"], issued_at=report["issued_at"])
            for req in [dict(valid, confirmed=1), dict(valid, issued_at=339), dict(valid, issued_at=401),
                        dict(valid, window=True), dict(valid, session="pb-view-a"), dict(valid, key="42:%1:11;"),
                        dict(valid, preview_id="0" * 64), dict(valid, extra=1), dict(request, confirmed=True)]:
                with self.assertRaises(ValueError):
                    self.pb["dispatch"](req)
            def queue(*args):
                self.assertEqual(args[:4], ("if-shell", "-F", "-t", "=paper:3"))
                self.assertIn("kill-window -t @7", args[-2])
                self.assertNotIn("echo hidden", str(args))
                return subprocess.CompletedProcess(args, 0, "changed", "")
            with patch.dict(self.pb, tmux=queue), self.assertRaises(ValueError):
                self.pb["dispatch"](valid)
            row["window_id"] = "@9"
            with self.assertRaises(ValueError):
                self.pb["dispatch"](valid)

    def test_linked_window_membership_is_checked_for_both_link_count_conventions(self):
        def sample(count, links, signature="%0.11.0|"):
            guard = f"42/$0/@1/0/1/{count}/{signature}/{links}/paper"
            return subprocess.CompletedProcess([], 0, f"{guard}\t0\t42:%0:11\t0\tDraft\n", "")
        root = (1, 11, 11, self.stamp, "bash")
        def inspect(result):
            with patch.dict(self.pb, tmux=lambda *args: result, process_sample=lambda: ({11: root}, {})):
                return self.pb["_close_members"]("42:%0:11", "paper", 0, self.stamp)[2]
        for count in [1, 2]:
            self.assertEqual(inspect(sample(count, "paper,paper__mac"))["mirrors"], 1)
        for result in (sample(2, "paper,notes"), sample(1, "paper", "%0.11.0|%1.12.0|"),
                       sample(2, "paper"), sample(1, "paper,notes;foo")):
            with self.assertRaises(ValueError):
                inspect(result)

    def test_named_window_rejects_overrides_and_bad_names_before_touching_tmux(self):
        base = dict(action="open", protocol_version=1, client="demo0001",
                    path="/", session="paper", window_name="Review", window_token="b" * 32)
        wrong = [dict(base, **updates) for updates in (
            dict(session="paper__mac"), dict(session="pb-view-demo"), dict(window_name="a\n"),
            dict(window_name="  "), dict(window_name="x;"), dict(window_name="#(false)"),
            dict(window_name=1), dict(window_name="x"*81), dict(window_token=True),
            dict(window_token="a"*33), dict(window_token="X"*32), dict(client="invalid"),
            dict(exact=""), dict(choice=None))]
        wrong += [{k: v for k, v in base.items() if k != field}
                  for field in ("window_name", "window_token", "protocol_version")]
        with tempfile.TemporaryDirectory() as tmp, patch.dict(
                self.pb, tmux=lambda *a, **kw: self.fail("unexpected tmux request"), BASE=Path(tmp)):
            for request in wrong:
                with self.subTest(request=request), self.assertRaises(ValueError):
                    self.pb["dispatch"](request)

    def test_named_window_reuses_only_the_matching_live_tag_and_path(self):
        token = "c" * 32
        tag = "paper\t42:%1:4\t" + token + "\n"
        request = dict(action="open", protocol_version=1, client="demo0001",
                       path="/", session="paper", window_name="Review", window_token=token)
        row = dict(session="paper", key="42:%1:4", name="Review", path="/", target="paper:2.1")

        def mux(*args, **kwargs):
            self.assertEqual(args[:2], ("list-panes", "-a"))
            return subprocess.CompletedProcess(args, 0, tag, "")

        with tempfile.TemporaryDirectory() as tmp, patch.dict(self.pb, tmux=mux, panes=lambda: [row], BASE=Path(tmp)):
            self.assertEqual(self.pb["dispatch"](request)["pane"], row)
            for change in [dict(window_name="Other"), dict(session="other"), dict(path=tmp)]:
                with self.assertRaises(ValueError):
                    self.pb["dispatch"](dict(request, **change))
            tag += tag.replace("42:%1:4", "42:%2:5")
            with self.assertRaisesRegex(ValueError, "Ambiguous"):
                self.pb["dispatch"](request)

    def test_plain_terminal_requires_a_private_view(self):
        with patch.dict(self.pb, tmux=lambda *args, **kwargs: self.fail("shared view changed")):
            with self.assertRaisesRegex(ValueError, "requires --active-pane"):
                self.pb["attach"]("fixture00", "paper", "42:%3:13", plain=True)

    def test_hyperlink_opt_in_requires_a_supported_private_terminal(self):
        with patch.dict(self.pb, _private_view_minor=lambda: 3, panes=lambda: self.fail("no attachment")):
            for flags in ({}, {"active_pane": True}, {"plain": True}, {"active_pane": True, "plain": True}):
                with self.assertRaises(ValueError):
                    self.pb["attach"]("fixture00", "paper", "42:%3:13", hyperlinks=True, **flags)

    def test_isolated_attach_selects_pane_only_in_the_attaching_client_queue(self):
        calls = []
        row = {"session": "paper", "key": "42:%3:13", "target": "paper:1.2"}

        def tmux(*args, **kwargs):
            calls.append(args)
            if args[0] == "-V":
                return subprocess.CompletedProcess(args, 0, "tmux 3.4", "")
            if args[0] == "has-session":
                return subprocess.CompletedProcess(args, 1, "", "no session")
            if args[0] == "new-session":
                value = "$7:@13:4" if "#{window_id}" in args[4] else "$7"
                return subprocess.CompletedProcess(args, 0, value + "\n", "")
            return subprocess.CompletedProcess(args, 0, "", "")

        with tempfile.TemporaryDirectory() as tmp, \
             patch.dict(self.pb, tmux=tmux, panes=lambda: [row], BASE=Path(tmp)), \
             patch.object(self.pb["uuid"], "uuid4", return_value=type("Token", (), {"hex": "a" * 32})()), \
             patch.object(self.pb["os"], "isatty", return_value=True), \
             patch.object(self.pb["os"], "execvp") as execute:
            self.pb["attach"]("fixture00", "paper", row["key"], active_pane=True, plain=True)
        for name, value in (("status", "off"), ("prefix", "None"), ("prefix2", "None")):
            self.assertIn(("set-option", "-t", "$7", name, value), calls)
        self.assertFalse(any("-g" in call for call in calls))
        self.assertNotIn("select-pane", [call[0] for call in calls])
        view = "=pb-view-i-" + "a" * 32 + "-fixture00-paper"
        link = next(call for call in calls if call[0] == "if-shell")
        self.assertEqual(link[3:5], ("$7:4", "#{==:#{window_id},@13}"))
        self.assertEqual(shlex.split(link[5]), ["link-window", "-k", "-s", "=paper:1", "-t", "$7:4"])
        self.assertNotIn("select-window", [call[0] for call in calls])
        execute.assert_called_once()
        binary, command = execute.call_args.args
        self.assertEqual(binary, "tmux")
        self.assertEqual(command[:6], ["tmux", "if-shell", "-F", "-t", "$7:",
                                      "#{m:*|42:%3:13|*,#{P:|#{pid}:#{pane_id}:#{pane_pid}|}}"])
        self.assertEqual(shlex.split(command[6]), ["attach-session", "-f", "active-pane,ignore-size",
                                                   "-t", view, ";", "select-pane", "-t", "%3", ";",
                                                   "set-option", "-t", "$7", "destroy-unattached", "on"])
        self.assertIn("kill-session", command[7])
        with patch.dict(self.pb, tmux=tmux, panes=lambda: [row]), \
             patch.object(self.pb["os"], "isatty", return_value=True), \
             patch.object(self.pb["os"], "execvp") as execute:
            self.pb["attach"]("fixture00", "paper", row["key"], active_pane=True, plain=True, hyperlinks=True)
        self.assertEqual(execute.call_args.args[1][:4], ["tmux", "-T", "hyperlinks", "if-shell"])
        self.assertFalse(any("-g" in call or "terminal-features" in call for call in calls))

        moved = [row, dict(row, target="paper:2.0")]
        with patch.dict(self.pb, tmux=tmux, panes=lambda: [moved.pop(0)]), \
             patch.object(self.pb["os"], "isatty", return_value=True), \
             patch.object(self.pb["os"], "execvp") as execute:
            with self.assertRaisesRegex(ValueError, "changed before attachment"):
                self.pb["attach"]("fixture00", "paper", row["key"], active_pane=True)
        execute.assert_not_called()
        self.assertEqual(calls[-1][:4], ("if-shell", "-F", "-t", "$7:"))
        self.assertTrue(any(c[0] == "select-window" and c[2].endswith(":1") for c in calls))

    def test_unsupported_isolated_attach_is_inert(self):
        with patch.dict(self.pb, panes=lambda: self.fail("unsupported option queried panes")), \
             patch.dict(self.pb, tmux=lambda *args, **kwargs:
                        subprocess.CompletedProcess(args, 0, "tmux 3.8", "")):
            with self.assertRaisesRegex(ValueError, "active-pane"):
                self.pb["attach"]("fixture00", "paper", "42:%3:13", active_pane=True)

    def test_open_escapes_tmux_formats_and_verifies_the_new_window_cwd(self):
        calls = []

        def tmux(*args, **kwargs):
            calls.append(args)
            if args[0] == "has-session":
                return subprocess.CompletedProcess(args, 0, "", "")
            if args[0] == "new-window":
                return subprocess.CompletedProcess(args, 0, f"42:%3:13\t{root}\n", "")
            raise AssertionError(args)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Paper # ## #{host}"
            root.mkdir()
            wrong = [dict(session="paper", key="42:%3:13", path=tmp)]
            with patch.dict(self.pb, tmux=tmux, panes=lambda: wrong if calls else [], BASE=Path(tmp)), \
                 patch.object(self.pb["time"], "sleep") as pause:
                with self.assertRaisesRegex(ValueError, "directory"):
                    self.pb["open_project"](dict(session="paper", path=str(root), client="fixture00"))
            command, = [call for call in calls if call[0] == "new-window"]
            self.assertEqual(command[command.index("-c") + 1], str(root.resolve()).replace("#", "##"))
            self.assertLessEqual(sum(call.args[0] for call in pause.call_args_list), 1.0)

    def test_open_rechecks_only_the_created_pane_until_its_cwd_is_ready(self):
        confirm = self.pb["_confirm_open_pane"]
        with tempfile.TemporaryDirectory() as tmp, patch.object(self.pb["time"], "sleep") as pause:
            root = Path(tmp).resolve()
            row = dict(session="paper", key="42:%3:13", path=tmp, name="Review")
            other = dict(row, key="42:%4:14")
            for name in (None, "Review"):
                reads = iter([[other, dict(row, path="")], [dict(row, path="/")], [other, row]])
                with patch.dict(self.pb, panes=lambda: next(reads)):
                    self.assertEqual(confirm("paper", row["key"], root, name=name), row)
            self.assertEqual(pause.call_count, 4)
            for replacement in (other, dict(row, session="other"), dict(row, name="Other")):
                reads = iter([[dict(row, path="/")], [replacement], [row]])
                with patch.dict(self.pb, panes=lambda: next(reads)), self.assertRaises(ValueError):
                    confirm("paper", row["key"], root, name="Review")
            pause.reset_mock()
            moved = dict(row, path="/")
            with patch.dict(self.pb, panes=lambda: [moved]):
                with self.assertRaises(ValueError):
                    confirm("paper", row["key"], root, name="Review", created=False)
                self.assertEqual(confirm("paper", row["key"], root, recipe_path=tmp), moved)
                with self.assertRaises(ValueError):
                    confirm("paper", row["key"], root, recipe_path="/")
            pause.assert_not_called()

    def test_shortcut_confirms_the_created_window_and_child_before_unlocking(self):
        remote = runpy.run_path(str(ROOT / "host/remote_ensure_window.py"))
        confirm = remote["_created_directory_pane"]
        key = "tmux:42:%3:13"

        def check(*rows):
            replies = iter(rows)

            def mux(*args, **kwargs):
                self.assertEqual(args[:4], ("display-message", "-p", "-t", "=paper:1"))
                return subprocess.CompletedProcess(args, 0, next(replies) + "\n", "")

            with patch.dict(confirm.__globals__, run_tmux=mux):
                return confirm("=paper:1", "@4", key, root)

        with tempfile.TemporaryDirectory() as tmp, patch.object(remote["time"], "sleep"):
            root = str(Path(tmp).resolve())
            pending = f"@4\t{key}\t0\t2\t"
            correct = pending + root
            self.assertEqual(check(pending, pending + "/", correct), 2)
            for changed in (correct.replace("@4", "@5"), correct.replace(":13", ":14"),
                            correct.replace("\t0\t", "\t1\t"), ""):
                self.assertIsNone(check(pending, changed, correct))
            self.assertIsNone(check(*([pending + "/"] * 10)))


class TerminalReuseTests(unittest.TestCase):
    def setUp(self):
        self.handle = runpy.run_path(str(HELPER))["handle"]
        self.module = self.handle.__globals__
        self.session = "sketchbook"
        self.pane = {"tty_name": "/dev/ttys004", "pane_id": 5, "title": ""}
        self.state = (["22"], {"WEZTERM_UNIX_SOCKET": "current"}, [self.pane])

    def resolve(self, processes, title="", host="studio-box"):
        self.pane["title"] = title
        with patch.dict(self.module, {
            "paired_host": lambda: host,
            "read_tty_processes": lambda ttys: processes,
            "find_wezterm_cli": lambda: "wezterm",
            "_probe_wezterm_state": lambda cli: self.state,
            "wezterm_states": lambda cli, state: iter([state]),
        }):
            return self.handle("resolve", self.session, "wezterm", False, [])["view"]

    def test_existing_views_and_direct_attach(self):
        for view in ["sketchbook__mac", "sketchbook"]:
            with self.subTest(view=view):
                commands = f"tmux has-session -t '=sketchbook' || true; exec tmux attach-session -t '={view}'"
                ps = f"ttys004 /usr/bin/ssh -o ControlMaster=auto -t studio-box {commands}"
                self.assertEqual(view, self.resolve(ps))

    def test_local_tmux_client_matching_without_ssh(self):
        ps = "ttys004 /opt/homebrew/bin/tmux attach-session -t '=sketchbook__mac'"
        self.assertEqual("sketchbook__mac", self.resolve(ps, host=""))
        self.assertEqual("sketchbook", self.resolve("ttys004 tmux attach -t '=sketchbook'", host=""))

    def test_ignore_wrong_host_side_view_stale_title_and_similar_name(self):
        for command in [
            "/bin/zsh -l",
            "ssh another-host tmux attach-session -t '=sketchbook__mac'",
            "ssh another-host echo studio-box tmux attach-session -t '=sketchbook__mac'",
            "ssh studio-box tmux attach-session -t '=sketchbook__mac-side-a1b2'",
            "ssh studio-box tmux attach-session -t '=sketchbook2__mac'",
        ]:
            with self.subTest(command=command):
                self.assertEqual("sketchbook__mac", self.resolve("ttys004 " + command, "sketchbook__mac:7:name"))

    def test_interactive_ssh_uses_live_title(self):
        self.assertEqual("sketchbook__mac", self.resolve("ttys004 ssh studio-box", "sketchbook__mac:7:name"))

    def test_focus_existing_window_in_second_gui_and_skip_lookup_for_side_open(self):
        other = (["33"], {"WEZTERM_UNIX_SOCKET": "other"}, [self.pane])
        with patch.dict(self.module, {
            "paired_host": lambda: "studio-box",
            "read_tty_processes": lambda ttys: "ttys004 ssh studio-box tmux attach -t '=sketchbook__mac'",
            "find_wezterm_cli": lambda: "wezterm",
            "_probe_wezterm_state": lambda cli: self.state,
            "wezterm_states": lambda cli, state: iter([([], {}, []), other]),
            "wezterm_focus": lambda cli, match: match[2],
            "wezterm_spawn": lambda cli, cmd, new_window, state: {"spawn": new_window},
        }):
            self.assertEqual({"WEZTERM_UNIX_SOCKET": "other"}, self.handle("open", "sketchbook__mac", "wezterm", False, ["attach"]))
            self.assertEqual({"spawn": True}, self.handle("open", "sketchbook__mac-side", "wezterm", True, ["attach"]))

    def front_targets(self, clients, *, pid=None, guis=("22",)):
        # WezTerm reports an active pane in *every* tab, including hidden tabs.
        panes = [
            {"pane_id": 0, "tab_id": 1, "is_active": True, "title": "sketchbook__mac:7:paper"},
            {"pane_id": 5, "tab_id": 2, "is_active": True, "title": "lantern__mac:8:atlas"},
            {"pane_id": 8, "tab_id": 3, "is_active": True, "title": "shell"},
        ]

        def run(args, **kwargs):
            self.assertIn("--no-auto-start", args)
            self.assertEqual(kwargs["env"]["WEZTERM_UNIX_SOCKET"], "gui-22")
            if "list-clients" in args:
                if isinstance(clients, Exception):
                    raise clients
                return subprocess.CompletedProcess(args, 0, json.dumps(clients), "")
            self.assertIn("list", args)
            return subprocess.CompletedProcess(args, 0, json.dumps(panes), "")

        with patch.dict(self.module, {
            "find_wezterm_cli": lambda: Path("wezterm"),
            "live_wezterm_gui_pids": lambda: list(guis),
            "wezterm_env": lambda ids: {"WEZTERM_UNIX_SOCKET": "gui-" + ids[0]},
        }), patch("subprocess.run", side_effect=run):
            kwargs = {} if pid is None else {"frontmost_pid": pid}
            return self.handle("frontmost", "", "auto", False, [], assume_frontmost=True, **kwargs)["targets"]

    def test_frontmost_suppresses_only_the_focused_tab(self):
        self.assertEqual(self.front_targets([{"pid": 22, "focused_pane_id": 5}]), ["lantern:8"])
        self.assertEqual(self.front_targets([{"pid": 22, "focused_pane_id": 0}]), ["sketchbook:7"])
        clients = [{"pid": 33, "focused_pane_id": 0}, {"pid": 22, "focused_pane_id": 5}]
        self.assertEqual(self.front_targets(clients, pid=22, guis=("33", "22")), ["lantern:8"])

    def test_direct_read_requires_the_paired_tty_and_foreground_gui(self):
        view = "sketchbook__mac-side-b8"
        rows = [dict(self.pane, title=view + ":7:paper", is_active=True),
                dict(self.pane, pane_id=22, tty_name="/dev/ttys006", title="lantern:8:atlas", is_active=True)]
        def listing(cli, env, command="list", **kw):
            return [{"pid": 22, "focused_pane_id": 5}] if command == "list-clients" else rows
        def probe(ps, host="studio-box"):
            def processes(ttys):
                self.assertEqual(ttys, ["ttys004"])
                return ps
            with patch.dict(self.module, {
                "find_wezterm_cli": lambda: "wezterm", "live_wezterm_gui_pids": lambda: ["22"],
                "wezterm_env": lambda ids: {}, "wezterm_list": listing, "paired_host": lambda: host,
                "read_tty_processes": processes,
            }):
                return self.handle("frontmost", "", "auto", False, [], assume_frontmost=True,
                                   frontmost_pid=22).get("verified_target")
        attach = f"tmux attach-session -t '={view}'"
        self.assertEqual(probe("ttys004 ssh studio-box " + attach), "sketchbook:7")
        self.assertEqual(probe("ttys004 " + attach, host=""), "sketchbook:7")
        for command in ("ttys004 zsh -l", "ttys004 ssh other " + attach,
                        "ttys006 ssh studio-box " + attach, "ttys004 ssh studio-box tmux attach -t '=lantern'"):
            self.assertIsNone(probe(command))
        rows[0]["is_active"] = False
        self.assertIsNone(probe("ttys004 ssh studio-box " + attach))

    def test_uncertain_or_non_tmux_focus_never_mutes_background_alerts(self):
        for clients in (
            [], None, [None], [{}], [{"pid": 22, "focused_pane_id": None}],
            [{"pid": 22, "focused_pane_id": 8}], [{"pid": 22, "focused_pane_id": 999}],
            [{"pid": 33, "focused_pane_id": 5}],
            [{"pid": 22, "focused_pane_id": 5}, {"pid": 22, "focused_pane_id": 0}],
            subprocess.TimeoutExpired("list-clients", 1),
        ):
            with self.subTest(clients=clients):
                self.assertEqual(self.front_targets(clients), [])
        self.assertEqual(self.front_targets([], guis=("33", "22")), [])

    def test_reject_private_pb_view_session_keys_and_frontmost_titles(self):
        for mode, key, cmd in (
            ("resolve", "pb-view-i-demo", []),
            ("focus", "pb-view-i-demo__mac", []),
            ("open", "pb-view-i-demo__mac", ["true"]),
        ):
            with self.subTest(mode=mode, key=key):
                with self.assertRaises(ValueError):
                    self.handle(mode, key, "wezterm", False, cmd)

        private_row = dict(
            self.pane,
            title="pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook:0:bash",
            is_active=True,
        )

        def listing(cli, env, command="list", **kw):
            return [{"pid": 22, "focused_pane_id": 5}] if command == "list-clients" else [private_row]

        with patch.dict(self.module, {
            "find_wezterm_cli": lambda: "wezterm",
            "live_wezterm_gui_pids": lambda: ["22"],
            "wezterm_env": lambda ids: {},
            "wezterm_list": listing,
            "paired_host": lambda: "studio-box",
            "read_tty_processes": lambda ttys: "ttys004 ssh studio-box tmux attach-session -t '=sketchbook__mac'",
        }):
            res = self.handle("frontmost", "", "auto", False, [], assume_frontmost=True, frontmost_pid=22)
        self.assertEqual(res["targets"], [])
        self.assertNotIn("verified_target", res)


class RemoteTmuxCtlTests(unittest.TestCase):
    def test_wildcard_scope_scans_all_base_sessions_and_skips_mac_views(self):
        mod = load_remote_tmux_ctl()
        panes_stdout = "\n".join([
            "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook\t@1\t0\tsketch_task_0101_abcd\t1\t1001\tbash\t/project/demo\t0\t1\t",
            "sketchbook\t@1\t20\tsketch_task_0101_abcd\t1\t1001\tbash\t/project/demo\t0\t1\t",
            "sketchbook__mac\t@1\t20\tsketch_task_0101_abcd\t1\t1001\tbash\t/project/demo\t0\t1\t",
            "lantern\t@2\t21\tproj_task_0101_ef12\t1\t1002\tzsh\t/project/atlas\t0\t\t",
            "lantern\t@3\t1\tanchor\t1\t1003\tbash\t/project/atlas\t0\t\tlantern:anchor",
        ])

        def fake_tmux(*args, check=True):
            if args[0] == "list-panes":
                return subprocess.CompletedProcess(["tmux", *args], 0, panes_stdout, "")
            if args[0] == "list-clients":
                return subprocess.CompletedProcess(["tmux", *args], 0, "", "")
            raise AssertionError(f"unexpected tmux args: {args}")

        with patch.object(mod, "SCOPE", "*"), \
             patch.object(mod, "run_tmux", side_effect=fake_tmux), \
             patch.object(mod, "has_child_processes", return_value=False):
            found = mod.collect_idle_temp_windows()

        self.assertEqual([w["window_id"] for w in found], ["@2", "@1"])
        self.assertEqual(found[1]["session"], "sketchbook")
        self.assertEqual(found[1]["window_index"], 20)
        with self.assertRaises(ValueError):
            mod.op_rename({
                "target": "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook:0",
                "new_name": "paper",
            })

    def test_wildcard_scope_allows_renaming_any_valid_session(self):
        mod = load_remote_tmux_ctl()
        calls = []

        def fake_tmux(*args, check=True):
            calls.append(args)
            if args[0] == "display-message":
                return subprocess.CompletedProcess(["tmux", *args], 0, "@9\n", "")
            if args[0] == "list-clients":
                return subprocess.CompletedProcess(["tmux", *args], 0, "", "")
            return subprocess.CompletedProcess(["tmux", *args], 0, "", "")

        with patch.object(mod, "SCOPE", "*"), \
             patch.object(mod, "run_tmux", side_effect=fake_tmux):
            res = mod.op_rename({"target": "sketchbook__mac:4", "new_name": "paper_planes"})

        self.assertTrue(res["ok"])
        self.assertEqual(res["session"], "sketchbook")
        self.assertEqual(res["window_id"], "@9")
        self.assertIn(("rename-window", "-t", "@9", "paper_planes"), calls)


if __name__ == "__main__":
    unittest.main()
