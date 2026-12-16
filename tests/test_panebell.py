import concurrent.futures
import importlib.util
import json
import os
from pathlib import Path
import runpy
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch


def _load_panebell():
    source = Path(__file__).resolve().parents[1] / "panebell.py"
    spec = importlib.util.spec_from_file_location("panebell", source)
    module = importlib.util.module_from_spec(spec)
    sys.modules["panebell"] = module
    spec.loader.exec_module(module)
    return module


pb = _load_panebell()


class InboxTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        env = patch.object(pb, "BASE", self.base)
        env.start()
        self.addCleanup(env.stop)

    def test_wait_finish_replay_ack(self):
        event = dict(id="demo-r1", name="Paper Planes", summary="Colours")
        pb.emit(dict(event, state="waiting"))
        pb.dispatch(dict(action="read", id=event["id"]))
        self.assertEqual(pb.inbox()[0]["state"], "waiting")
        pb.emit(dict(event, state="clear"))
        self.assertEqual(pb.inbox(), [])
        pb.emit(dict(event, state="waiting"))
        self.assertEqual(pb.inbox(), [])
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            list(pool.map(lambda _: pb.emit(dict(event, state="complete")), range(8)))
        self.assertEqual([e["id"] for e in pb.inbox()], ["demo-r1"])
        pb.dispatch(dict(action="read", id=event["id"]))
        for state in ("waiting", "clear", "complete"):
            pb.emit(dict(event, state=state))
        self.assertEqual(pb.inbox(), [])

    def test_pi_install_opt_in_dry_run_idempotence_and_conflict(self):
        with patch.dict(os.environ, {"PI_CODING_AGENT_DIR": str(self.base)}):
            dest = Path(pb.install_pi(dry_run=True)["path"])
            self.assertFalse(dest.parent.exists())
            self.assertTrue(pb.install_pi()["changed"])
            self.assertTrue(dest.is_symlink() and dest.is_file())
            self.assertFalse(pb.install_pi()["changed"])
        other = self.base / "other"
        dest = other / "extensions/panebell-pi.js"
        dest.parent.mkdir(parents=True)
        dest.write_text("custom extension")
        with patch.dict(os.environ, {"PI_CODING_AGENT_DIR": str(other)}), self.assertRaises(ValueError):
            pb.install_pi()
        self.assertEqual(dest.read_text(), "custom extension")

    def test_agent_signals_survive_close_and_clear_on_new_work(self):
        where = {"pane": "81:%4:90", "session": "sketchbook", "path": "/demo"}
        first = ("pi", "paper-planes")
        with patch.object(pb, "current_location", return_value=where):
            pb.agent_signal(*first, "question", "q1")
            wait, = pb.agent_signals()
            self.assertEqual((wait["state"], wait["pane"]), ("question", "tmux:81:%4:90"))
            self.assertNotIn("paper-planes", str(wait))
            pb.agent_signal(*first, "working", "continue")
            pb.agent_signal(*first, "done", "finish")
            ready, = pb.agent_signals()
            pb.agent_signal(*first, "done", "finish")
            self.assertEqual(pb.agent_signals(), [ready])
            pb.agent_signal(*first, "closed", "exit")
            closed, = pb.agent_signals()
            self.assertEqual((closed["state"], closed["pane"], closed["event"]), ("done", "", "finish"))
            pb.agent_signal(*first, "ready", "reload")
            restored, = pb.agent_signals()
            self.assertEqual((restored["event"], restored["stamp"]), (ready["event"], ready["stamp"]))
            pb.agent_signal(*first, "working", "next")
            self.assertEqual([r["state"] for r in pb.agent_signals()], ["working"])
            pb.agent_signal("another", "paper-planes", "error", "fault")
            self.assertEqual(len(pb.agent_signals()), 2)
            self.assertEqual(pb.agent_signals()[0]["state"], "error")

    def test_claude_uses_explicit_lifecycle_and_resolves_the_matching_prompt(self):
        common = {"session_id": "sketchbook", "tool_input": {"x": "never persist this"},
                  "last_assistant_message": "no content", "tool_name": "AskUserQuestion", "tool_use_id": "q1"}
        def feed(kind, **kw):
            pb.claude_hook(dict(common, hook_event_name=kind, **kw))
            return pb.agent_signals()[0]
        with patch.object(pb, "current_location", return_value={"pane": "8:%1:22"}), \
             patch.object(pb, "claude_owner", return_value=os.getpid()):
            self.assertEqual(feed("SessionStart")["state"], "ready")
            self.assertEqual(feed("UserPromptSubmit")["state"], "working")
            wait = feed("PreToolUse")
            self.assertEqual(wait["state"], "question")
            self.assertEqual(feed("PermissionRequest"), wait)
            self.assertEqual(feed("PermissionRequest", tool_use_id=None), wait)
            self.assertEqual(feed("PostToolUse", tool_use_id="unrelated"), wait)
            self.assertEqual(feed("PostToolUse", tool_input={"answers": ["example"]})["state"], "working")
            first = feed("PermissionRequest", tool_name="Read", tool_use_id=None)
            self.assertEqual(first["state"], "permission")
            self.assertEqual(feed("PermissionRequest", tool_name="Write", tool_use_id="w1"), first)
            second = feed("PostToolUseFailure", tool_name="Read", tool_use_id="r1")
            self.assertEqual(second["state"], "permission")
            self.assertNotEqual(second["event"], first["event"])
            self.assertEqual(feed("PostToolUse", tool_name="Write", tool_use_id="w1")["state"], "working")
            self.assertEqual(feed("Elicitation")["state"], "question")
            self.assertEqual(feed("ElicitationResult")["state"], "working")
            result = feed("Stop")
            self.assertEqual(result["state"], "done")
            self.assertEqual(feed("Stop"), result)
            self.assertEqual(feed("UserPromptSubmit", agent_id="worker"), result)
            self.assertEqual(feed("UserPromptSubmit")["state"], "working")
            failed = feed("StopFailure")
            self.assertEqual(failed["state"], "error")
            ended = feed("SessionEnd")
            self.assertEqual((ended["state"], ended["event"], ended["pane"]), ("error", failed["event"], ""))
        data = (self.base / "events.sqlite3").read_bytes()
        for text in (b"never persist this", b"no content", b"sketchbook"):
            self.assertNotIn(text, data)

    def test_claude_install_is_scoped_and_preserves_existing_hooks(self):
        conf = self.base / "settings.json"
        existing = {"permissions": {"allow": []}, "hooks": {"Stop": [{"hooks": [
            {"type": "command", "command": "echo existing-audit"}]}]}}
        conf.write_text(json.dumps(existing))
        with patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": str(self.base)}):
            self.assertTrue(pb.install_claude(True)["changed"])
            self.assertEqual(json.loads(conf.read_text()), existing)
            self.assertTrue(pb.install_claude()["changed"])
            self.assertFalse(pb.install_claude()["changed"])
        after = json.loads(conf.read_text())
        self.assertEqual(after["permissions"], existing["permissions"])
        self.assertEqual(after["hooks"]["Stop"][0], existing["hooks"]["Stop"][0])
        self.assertEqual(after["hooks"]["PreToolUse"][0]["matcher"], "^AskUserQuestion$")
        backup = self.base / "backups/claude-settings.json.bak"
        self.assertEqual(json.loads(backup.read_text()), existing)
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)

    def test_agent_signal_unbound_wait_and_stale_owner_are_inert(self):
        with patch.object(pb, "current_location", return_value={}):
            pb.agent_signal("pi", "plane", "question", "lost")
            self.assertEqual(pb.agent_signals(), [])
        with patch.object(pb, "current_location", return_value={"pane": "81:%4:90"}):
            pb.agent_signal("pi", "plane", "permission", "prompt")
            with patch("os.kill", side_effect=ProcessLookupError):
                row, = pb.agent_signals()
                self.assertEqual(row["pane"], "")
            pb.agent_signal("pi", "second", "ready", "new-session")
            rows = pb.agent_signals()
            self.assertEqual([(r["state"], r["pane"]) for r in rows if r["pane"]],
                             [("ready", "tmux:81:%4:90")])
            for bad in (("bad/tool", "a", "done", "id"), ("pi", "", "ready", "id"),
                        ("pi", "a", "unknown", "id"), ("pi", "a", "error", "with space")):
                with self.assertRaises(ValueError):
                    pb.agent_signal(*bad)

    def test_unavailable_optional_signals_leave_other_receipts_intact(self):
        pb.emit({"id": "flight", "state": "complete"})
        with pb.database() as db:
            db.execute("CREATE TABLE agent_signals_v1(other_column TEXT)")
        self.assertIsNone(pb.agent_signals())
        self.assertEqual([event["id"] for event in pb.inbox()], ["flight"])

    def test_console_snapshot_excludes_old_prompts_after_a_redraw(self):
        record = "sketch\t3\t0\t90:%5:500\t0\tpaper\t/project/paper\tcodex\t1\t100\n"

        def read(command, *args, **kwargs):
            if command == "list-panes":
                return subprocess.CompletedProcess(args, 0, record, "")
            self.assertEqual(command, "capture-pane")
            history = "? 1 question\nshift+← to answer\n" if "-S" in args else ""
            return subprocess.CompletedProcess(args, 0, history + "Finished.\n›\n? for shortcuts\n", "")

        with patch.object(pb, "tmux", side_effect=read):
            pane, = pb.console_snapshot()["panes"]
        self.assertEqual(pane["state"], "waiting_input")
        self.assertEqual(pane["tail"], ["Finished.", "›", "? for shortcuts"])

    def test_opt_in_codex_callback(self):
        env = dict(os.environ, PANEBELL_STATE_DIR=str(self.base))
        env.pop("TMUX", None)
        env.pop("TMUX_PANE", None)
        msg = {"type":"agent-turn-complete","thread-id":"sample-thread","turn-id":"sample-turn",
               "cwd":"/","last-assistant-message":"Done"}
        cmd = [sys.executable, pb.__file__, "codex-notify", json.dumps(msg)]
        subprocess.run(cmd, env=env, check=True)
        self.assertEqual(pb.inbox(), [])
        # A completed notification can arrive after the terminal has closed.
        env.update(TMUX="/unused,1,0", TMUX_PANE="%12", TMUX_TMPDIR=str(self.base))
        subprocess.run(cmd, env=env, check=True)
        subprocess.run(cmd, env=env, check=True)
        self.assertEqual([row["id"] for row in pb.inbox()], ["codex:sample-thread:sample-turn"])

    def test_host_validation(self):
        self.assertEqual(pb.host({"sshHost":"sample-host"}), "sample-host")
        with self.assertRaises(ValueError):
            pb.host({"sshHost":"-Fother"})
        with self.assertRaises(ValueError):
            pb.open_project(dict(session="invalid:session", path="~"))


@unittest.skipUnless(shutil.which("tmux"), "requires tmux")
class ConnectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.cfg = self.home / "config.json"
        self.profile = self.home / "profile"
        self.profile.mkdir()
        self.conn = self.profile / "connection.json"
        self.state = self.home / "state"
        self.root = Path(pb.__file__).parent
        env = patch.dict(os.environ, HOME=str(self.home), PANEBELL_CONFIG=str(self.cfg),
                         PANEBELL_CONSOLE_PROFILE=str(self.profile), PANEBELL_STATE_DIR=str(self.state))
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("PANEBELL_EXPECTED_HOST", None)
        for name, value in (("CONFIG", self.cfg), ("BASE", self.state)):
            change = patch.object(pb, name, value)
            change.start()
            self.addCleanup(change.stop)
        self.rpc, self.term, self.files = [
            runpy.run_path(str(self.root / "helpers" / ("pb-" + name))) for name in ("connection", "terminal", "files")
        ]

    def test_sounds_only_and_profile_only_preserve_one_destination(self):
        for base, profile in [
            (None, {"ssh_host": "studio-box"}),
            ({"sshHost": "studio-box"}, {"notification_sound": True}),
            ({"ssh_host": "studio-box"}, {"sshHost": "studio-box"}),
        ]:
            with self.subTest(base=base, profile=profile):
                if base is not None:
                    self.cfg.write_text(json.dumps(base))
                self.conn.write_text(json.dumps(profile))
                self.assertEqual(pb.host(pb.config()), "studio-box")
                cli = subprocess.check_output([sys.executable, "-B", pb.__file__, "connection"], text=True)
                menu = json.loads(cli)
                self.assertEqual(menu["ssh_host"], "studio-box")
                self.assertEqual(menu.get("notification_sound"), profile.get("notification_sound"))
                self.assertEqual(self.term["paired_host"](), "studio-box")
                self.assertEqual(self.files["load_config"]()[0]["sshHost"], "studio-box")
                with patch("os.execv", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
                    self.rpc["main"](["rpc", "remote_tmux_ctl.py"])
                self.assertEqual(execute.call_args.args[1][-2], "studio-box")
                self.assertIn("/opt/homebrew/bin", execute.call_args.args[1][-1])

    def test_conflicts_and_invalid_aliases_block_every_action_before_io(self):
        self.cfg.write_text('{"sshHost":"studio-box"}')
        for other in ("other-box", "", "-invalid", None):
            with self.subTest(other=other), patch("os.execv") as execute, patch("subprocess.run") as run:
                self.conn.write_text(json.dumps({"ssh_host": other, "notification_sound": True}))
                for operation in (pb.config, self.term["paired_host"], lambda: self.files["handle"]({"op": "open"}),
                                  lambda: self.rpc["main"](["rpc", "remote_ensure_window.py"])):
                    with self.assertRaises(ValueError):
                        operation()
                with self.assertRaises(ValueError):
                    pb.run_setup(pb.argparse.Namespace(config="", helper_path="", ssh_host=None, host_only=False))
                execute.assert_not_called()
                run.assert_not_called()
                self.assertEqual(self.cfg.read_text(), '{"sshHost":"studio-box"}')
        with self.assertRaisesRegex(ValueError, "Conflicting"):
            pb.host({"ssh_host": "", "sshHost": "studio-box"})
        self.conn.write_text("{}")
        os.environ["PANEBELL_EXPECTED_HOST"] = ""
        with self.assertRaisesRegex(ValueError, "Relaunch"):
            self.rpc["load_config"]()
        self.conn.write_text("invalid")
        with self.assertRaises(ValueError):
            pb.config()

    def test_installer_checks_destination_before_creating_or_replacing_files(self):
        self.cfg.write_text('{"sshHost":"studio-box"}')
        self.conn.write_text('{"ssh_host":"other-box"}')
        for args in ([], ["--setup"]):
            result = subprocess.run([self.root / "install.sh", *args], capture_output=True, text=True,
                                    env=dict(os.environ, PANEBELL_APPS_DIR=str(self.home / "Applications")))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Conflicting SSH destinations", result.stderr)
            self.assertFalse((self.home / "Applications").exists())
        self.conn.write_text('{"notification_sound":true,"remoteHelper":"/opt/lantern/worker.py"}')
        inputs = pb.setup_inputs(pb.argparse.Namespace(config="", host_only=False, ssh_host=None))
        self.assertEqual(inputs[2:], ("studio-box", "/opt/lantern/worker.py"))

    def test_system_python_file_helper_and_minimal_path(self):
        self.conn.write_text('{"notification_sound":true}')
        os.environ["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        pb.ensure_tool_path()
        pb.ensure_tool_path()
        self.assertEqual(os.environ["PATH"].split(":"),
                         ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"])
        cmd = [sys.executable, "-B", str(self.root / "helpers/pb-files"), "--request"]
        result = subprocess.run(cmd, input=json.dumps(dict(op="resolve", path=str(self.home))),
                                text=True, capture_output=True, check=True)
        self.assertEqual(json.loads(result.stdout)["kind"], "directory")

    def test_setup_preserves_first_backup_even_with_zero_projects(self):
        original = b'{"ssh_host":"studio-box","projects":[],"terminal":"wezterm"}\n'
        self.cfg.write_bytes(original)
        backup = self.state / "backups/config.json.bak"
        args = pb.argparse.Namespace(config="", helper_path="", ssh_host="", host_only=False,
                                     dry_run=True, claude=False, codex=False, claude_settings="", codex_config="")
        with patch.object(pb, "safe_panes", return_value=[]):
            self.assertTrue(pb.run_setup(args)["config"]["changed"])
            self.assertFalse(backup.exists())
            args.dry_run = False
            self.assertTrue(pb.run_setup(args)["config"]["changed"])
            self.assertEqual(backup.read_bytes(), original)
            self.assertEqual(json.loads(self.cfg.read_text()), dict(sshHost="", projects=[], terminal="wezterm"))
            self.assertFalse(pb.run_setup(args)["config"]["changed"])
            args.ssh_host = "studio-box"
            with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, '{"live_panes":[]}')):
                self.assertTrue(pb.run_setup(args)["config"]["changed"])
            self.assertEqual(backup.read_bytes(), original)


class WindowTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.sock = str(self.base / "mux")
        self.fake = self.base / "bin"
        self.fake.mkdir()
        binary = shutil.which("tmux")
        wrapper = self.fake / "tmux"
        wrapper.write_text("#!/bin/sh\nexec "+shlex.quote(binary)+" -f /dev/null -S "+shlex.quote(self.sock)+' "$@"\n')
        wrapper.chmod(0o755)
        env = patch.dict(os.environ, {"PATH":str(self.fake)+":"+os.environ["PATH"],"TMUX":"",
                                     "PANEBELL_CONSOLE_PROFILE": str(self.base / "profile")})
        env.start()
        self.addCleanup(env.stop)
        state = patch.object(pb, "BASE", self.base / "state")
        state.start()
        self.addCleanup(state.stop)
        pb.tmux("new-session","-d","-s","anchor","sleep 180")
        self.addCleanup(pb.tmux, "kill-server", check=False)
        pb.tmux("set-option","-g","default-shell","/bin/sh")
        pb.tmux("set-option","-g","default-command","/bin/sh -i")
        self.a = self.base / "paper planes"
        self.b = self.base / "paper planes-extra"
        self.a.mkdir()
        self.b.mkdir()
        self.req = dict(action="open",client="synthetic123",session="sketch",path=str(self.a))

    def open(self, **args):
        return pb.dispatch(dict(self.req, **args))

    def test_directory_shortcuts_lock_fresh_home_and_reuse_real_path(self):
        home = self.base / "fresh"
        home.mkdir()
        env = dict(os.environ, HOME=str(home), PANEBELL_CONFIG=str(home / "config.json"),
                   XDG_RUNTIME_DIR=str(home / "missing"))
        helper = Path(pb.__file__).parent / "helpers/pb-ensure-window"
        alias = self.base / "folding"
        alias.symlink_to(self.a, target_is_directory=True)

        def open_project(folder, *options):
            args = [str(helper), "sketchbook", "1", "fold", str(folder), "--by-directory", "--json", *options]
            return json.loads(subprocess.check_output(args, env=env, text=True))

        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            results = list(pool.map(open_project, (self.a, alias)))
        self.assertEqual(sorted(row["created_window"] for row in results), [False, True])
        self.assertEqual(results[0]["pane_key"], results[1]["pane_key"])
        self.assertEqual((home / ".cache").stat().st_mode & 0o777, 0o700)
        self.assertEqual((home / ".cache/panebell-open.lock").stat().st_mode & 0o777, 0o600)
        runtime = home / "run"
        runtime.mkdir(mode=0o700)
        env["XDG_RUNTIME_DIR"] = str(runtime)
        sibling = open_project(self.b)
        self.assertTrue(sibling["created_window"])
        self.assertTrue((runtime / "panebell-open.lock").is_file())
        selected = open_project(alias, "--selected-pane", sibling["pane_key"], "--exact-pane")
        self.assertEqual(selected["pane_key"], sibling["pane_key"])
        self.assertFalse(selected["created_window"])
        literal = self.base / "Paper # ## #{host}"
        literal.mkdir()
        opened = open_project(literal)
        self.assertTrue(opened["created_window"])
        self.assertEqual(open_project(literal)["pane_key"], opened["pane_key"])

    def test_setup_and_snapshots_ignore_all_private_views(self):
        pb.tmux("new-session", "-d", "-s", "sketchbook", "-c", str(self.a))
        pb.tmux("kill-session", "-t", "=anchor")
        for name in ("sketchbook__mac", "sketchbook__mac-side", "pb-view-demo"):
            pb.tmux("new-session", "-d", "-t", "sketchbook", "-s", name)
        for request in (dict(action="snapshot"), dict(action="console_snapshot"),
                        dict(action="console_snapshot", protocol_version=1)):
            live = pb.dispatch(request)["panes"]
            self.assertEqual([p["session"] for p in live], ["sketchbook"])
        cfg = self.base / "config.json"
        cmd = [sys.executable, "-B", pb.__file__, "setup", "--config", str(cfg), "--no-claude", "--no-codex", "--json"]
        for flags in (["--dry-run"], []):
            out = subprocess.check_output(cmd + flags, text=True, env=dict(os.environ, HOME=str(self.base)))
            self.assertEqual([p["session"] for p in json.loads(out)["config"]["added_projects"]], ["sketchbook"])
        self.assertEqual([p["session"] for p in json.loads(cfg.read_text())["projects"]], ["sketchbook"])
        old = [dict(session="sketchbook__mac", path=str(self.a))]
        merged, added = pb.discover_projects(old + [dict(session="sketchbook__mac-side", path=str(self.b))],
                                             old, prefer_tilde=False)
        self.assertEqual((merged, added), (old, []))

    def test_route_by_identity_or_directory(self):
        first = self.open()["pane"]
        self.assertEqual(self.open()["pane"]["key"], first["key"])
        pb.tmux("rename-window", "-t", first["target"].split(".")[0], "renamed")
        self.assertEqual(self.open()["pane"]["key"], first["key"])
        pb.tmux("send-keys","-t",first["target"], "cd "+shlex.quote(str(self.b)), "Enter")
        for _ in range(100):
            if next(p for p in pb.panes() if p["key"]==first["key"])["path"]==str(self.b): break
            time.sleep(.02)
        new = self.open()["pane"]
        self.assertNotEqual(new["key"], first["key"])
        self.assertEqual(self.open(exact=first["key"])["pane"]["path"], str(self.b))
        sub = self.a / "origami"
        sub.mkdir()
        pb.tmux("new-window","-d","-t","=sketch:","-c",str(sub))
        for _ in range(100):
            if {p["path"] for p in pb.panes() if p["session"] == "sketch"} >= {str(self.a), str(sub)}: break
            time.sleep(.02)
        choices = self.open()["choices"]
        self.assertEqual({r["path"] for r in choices}, {str(sub), str(self.a)})
        chosen = self.open(choice=new["key"])["pane"]
        pb.tmux("kill-window","-t",chosen["target"].split(".")[0])
        with self.assertRaises(ValueError): self.open(choice=chosen["key"])
        self.assertEqual(self.open()["pane"]["path"],str(sub))

    def test_closed_wait_is_hidden_without_manufacturing_completion(self):
        pane = self.open()["pane"]
        pb.emit(dict(id="fold", state="waiting", session="sketch", path=str(self.a), pane=pane["key"]))
        self.assertEqual(len(pb.dispatch({"action":"snapshot"})["events"]), 1)
        pb.tmux("kill-session", "-t", "=sketch")
        self.assertEqual(pb.dispatch({"action":"snapshot"})["events"], [])
        self.assertEqual(pb.inbox()[0]["state"], "waiting")

    def test_permission_hook_observes_only_and_clears_on_resolution(self):
        pane = self.open()["pane"]
        env = dict(os.environ, PANEBELL_STATE_DIR=str(pb.BASE), TMUX_PANE=pane["key"].split(":")[1])
        cmd = [sys.executable, pb.__file__, "claude-hook"]
        def send(kind, tool="Read"):
            payload = dict(session_id="fictional-session", hook_event_name=kind, tool_name=tool,
                           tool_input={"file_path":"fixture-only-input"})
            result = subprocess.run(cmd, env=env, input=json.dumps(payload), text=True,
                                    capture_output=True, check=True)
            self.assertEqual(result.stdout, "")
        send("PermissionRequest")
        send("PermissionRequest")
        send("PermissionRequest", "Write")
        self.assertEqual(len(pb.inbox()), 2)
        self.assertTrue(all("fixture-only-input" not in e["summary"] for e in pb.inbox()))
        send("PostToolUse")
        self.assertEqual(len(pb.inbox()), 1)
        send("PostToolUseFailure", "Write")
        self.assertEqual(pb.inbox(), [])
        send("PermissionRequest")
        send("SessionEnd")
        self.assertEqual(pb.inbox(), [])

    def test_disconnected_inbox_through_cli(self):
        pane = self.open()["pane"]
        cfg = self.base / "config.json"
        cfg.write_text('{"projects":[]}')
        env = dict(os.environ, PANEBELL_CONFIG=str(cfg), PANEBELL_STATE_DIR=str(pb.BASE),
                   TMUX_PANE=pane["key"].split(":")[1])
        cmd = [sys.executable, pb.__file__]
        for state in ("waiting","complete","complete"):
            subprocess.run(cmd+["emit",state,"rainbow","--name","Lantern Atlas"],env=env,check=True)
        pb.tmux("kill-session","-t","=sketch")
        def rpc(action, **fields):
            res = subprocess.run(cmd+["request"], env=env, input=json.dumps(dict(action=action,**fields)),
                                 text=True,capture_output=True,check=True)
            return json.loads(res.stdout)
        self.assertEqual([x["state"] for x in rpc("snapshot")["events"]], ["complete"])
        rpc("read", id="rainbow")
        self.assertEqual(rpc("snapshot")["events"],[])

    def test_setup_scans_tmux_and_losslessly_merges_claude_and_codex(self):
        fake_home = self.base / "home"
        proj_a = fake_home / "Sandbox/paper-planes"
        proj_b = fake_home / "Sandbox/lantern-atlas"
        proj_a.mkdir(parents=True)
        proj_b.mkdir(parents=True)
        pb.tmux("new-session", "-d", "-s", "sketchbook", "-c", str(proj_a))
        pb.tmux("kill-session", "-t", "=anchor")
        pb.tmux("new-window", "-d", "-t", "=sketchbook:", "-c", str(proj_a))
        pb.tmux("new-window", "-d", "-t", "=sketchbook:", "-c", str(proj_b))
        pb.tmux("new-session", "-d", "-s", "home_only", "-c", str(fake_home))

        cfg = fake_home / ".config/panebell/config.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps({
            "sshHost": "",
            "terminal": "wezterm",
            "projects": [{"name": "Paper Planes Custom", "session": "sketchbook", "path": "~/Sandbox/paper-planes"}],
        }))

        claude_cfg = fake_home / ".claude/settings.json"
        claude_cfg.parent.mkdir(parents=True)
        claude_cfg.write_text(json.dumps({
            "model": "sonnet",
            "hooks": {
                "PermissionRequest": [
                    {"matcher": "Bash", "hooks": [{"type": "command", "command": "echo existing-audit"}]}
                ]
            },
        }))

        forward_log = self.base / "forwarded.json"
        forward_script = self.base / "existing_notify.py"
        forward_script.write_text(
            "#!/usr/bin/env python3\nimport pathlib, sys\n"
            f"pathlib.Path({str(forward_log)!r}).write_text(sys.argv[-1])\n"
        )
        forward_script.chmod(0o755)

        codex_cfg = fake_home / ".codex/config.toml"
        codex_cfg.parent.mkdir(parents=True)
        codex_cfg.write_text(
            '# User Codex settings\n'
            'model = "o3"\n'
            f'notify = [{json.dumps(sys.executable)}, {json.dumps(str(forward_script))}] # keep bell\n\n'
            '[projects."~/Sandbox/paper-planes"]\n'
            'trust_level = "trusted"\n'
        )

        helper_dest = fake_home / ".local/lib/panebell/panebell.py"
        env = dict(os.environ, HOME=str(fake_home), PANEBELL_CONFIG=str(cfg), PANEBELL_STATE_DIR=str(pb.BASE))
        cmd = [sys.executable, pb.__file__, "setup", "--helper-path", str(helper_dest), "--json"]

        # 1. Dry-run leaves every file untouched
        dry = json.loads(subprocess.run(cmd + ["--dry-run"], env=env, text=True, capture_output=True, check=True).stdout)
        self.assertTrue(dry["config"]["changed"])
        self.assertEqual([p["path"] for p in dry["config"]["added_projects"]], ["~/Sandbox/lantern-atlas"])
        self.assertFalse(helper_dest.exists())
        self.assertEqual(len(json.loads(cfg.read_text())["projects"]), 1)

        # 2. Apply setup and verify lossless merges + bare-home filtering + deduplication
        applied = json.loads(subprocess.run(cmd, env=env, text=True, capture_output=True, check=True).stdout)
        self.assertTrue(helper_dest.is_file())
        saved_cfg = json.loads(cfg.read_text())
        self.assertEqual(saved_cfg["terminal"], "wezterm")
        self.assertEqual(saved_cfg["projects"], [
            {"name": "Paper Planes Custom", "session": "sketchbook", "path": "~/Sandbox/paper-planes"},
            {"name": "lantern-atlas", "session": "sketchbook", "path": "~/Sandbox/lantern-atlas"},
        ])

        saved_claude = json.loads(claude_cfg.read_text())
        self.assertEqual(saved_claude["model"], "sonnet")
        self.assertEqual(len(saved_claude["hooks"]["PermissionRequest"]), 2)
        self.assertEqual(saved_claude["hooks"]["PermissionRequest"][0]["matcher"], "Bash")
        for ev in pb.CLAUDE_EVENTS:
            self.assertTrue(any("claude-hook" in h["command"] for g in saved_claude["hooks"][ev] for h in g["hooks"]))

        saved_codex_raw = codex_cfg.read_text()
        self.assertIn("# keep bell", saved_codex_raw)
        self.assertIn('[projects."~/Sandbox/paper-planes"]', saved_codex_raw)
        self.assertLess(saved_codex_raw.index("notify ="), saved_codex_raw.index('[projects."~/Sandbox/paper-planes"]'))
        self.assertEqual(applied["codex"]["mode"], "chained")

        # 3. Re-running setup is strictly idempotent
        rerun = json.loads(subprocess.run(cmd, env=env, text=True, capture_output=True, check=True).stdout)
        self.assertFalse(rerun["config"]["changed"])
        self.assertFalse(rerun["claude"]["changed"])
        self.assertFalse(rerun["codex"]["changed"])

        # 4. Chained Codex notify records inbox receipt AND forwards to user's original notifier
        pane = next(p for p in pb.panes() if p["session"] == "sketchbook")
        notify_argv = applied["codex"]["notify"]
        payload = json.dumps({
            "type": "agent-turn-complete",
            "thread-id": "t-chain",
            "turn-id": "u-1",
            "cwd": str(proj_a),
            "last-assistant-message": "Completed origami check.",
        })
        notify_env = dict(env, TMUX=self.sock + ",1,0", TMUX_PANE=pane["key"].split(":")[1])
        subprocess.run([*notify_argv, payload], env=notify_env, check=True)
        self.assertEqual(json.loads(forward_log.read_text())["turn-id"], "u-1")
        self.assertTrue(any(e["id"] == "codex:t-chain:u-1" for e in pb.inbox()))

    def test_codex_toml_insertion_before_leading_table(self):
        codex_cfg = self.base / "leading_table.toml"
        codex_cfg.write_text('[mcp_servers.sample]\ncommand = "python3"\n')
        res = pb.merge_codex_notify(codex_cfg, self.base / "panebell.py")
        self.assertEqual(res["mode"], "set")
        body = codex_cfg.read_text()
        self.assertTrue(body.startswith("notify = ["))
        self.assertIn('\n[mcp_servers.sample]\ncommand = "python3"\n', body)
        self.assertFalse(pb.merge_codex_notify(codex_cfg, self.base / "panebell.py")["changed"])

    def test_ssh_host_setup_and_install_script_setup_flag(self):
        remote_home = self.base / "remote_home"
        remote_proj = remote_home / "Sandbox/paper-planes"
        remote_proj.mkdir(parents=True)
        (remote_home / ".claude").mkdir(parents=True)
        (remote_home / ".codex").mkdir(parents=True)
        pb.tmux("new-session", "-d", "-s", "sketchbook", "-c", str(remote_proj))
        pb.tmux("kill-session", "-t", "=anchor")

        fake_ssh = self.base / "fake_ssh"
        fake_ssh.write_text(
            "#!/usr/bin/env python3\n"
            "import os, subprocess, sys\n"
            "cmd = sys.argv[-1]\n"
            f"env = dict(os.environ, HOME={str(remote_home)!r}, PATH={os.environ['PATH']!r})\n"
            "sys.exit(subprocess.run(['/bin/sh', '-c', cmd], env=env).returncode)\n"
        )
        fake_ssh.chmod(0o755)

        mac_cfg = self.base / "mac_home/.config/panebell/config.json"
        mac_cfg.parent.mkdir(parents=True)
        original = b'{"sshHost":"","terminal":"wezterm","projects":[]}\n'
        mac_cfg.write_bytes(original)
        with patch.object(pb, "SSH", [str(fake_ssh)]):
            ns = pb.argparse.Namespace(
                config=str(mac_cfg),
                helper_path="",
                ssh_host="studio-box",
                host_only=False,
                claude=None,
                codex=None,
                claude_settings="",
                codex_config="",
                dry_run=False,
                json=True,
            )
            rep = pb.run_setup(ns)
        self.assertEqual(rep["ssh_host"], "studio-box")
        self.assertEqual((pb.BASE / "backups/config.json.bak").read_bytes(), original)
        saved_mac = json.loads(mac_cfg.read_text())
        self.assertEqual(saved_mac["sshHost"], "studio-box")
        self.assertEqual(saved_mac["projects"], [
            {"name": "paper-planes", "session": "sketchbook", "path": str(remote_proj)}
        ])
        self.assertTrue((remote_home / ".local/lib/panebell/panebell.py").is_file())
        self.assertTrue((remote_home / ".claude/settings.json").is_file())
        self.assertTrue((remote_home / ".codex/config.toml").is_file())

        # Exercise install.sh --setup end-to-end with a lightweight stub build.sh
        checkout = self.base / "checkout"
        (checkout / "scripts").mkdir(parents=True)
        root_dir = Path(pb.__file__).resolve().parent
        shutil.copy2(root_dir / "install.sh", checkout / "install.sh")
        shutil.copy2(root_dir / "scripts/install-host.sh", checkout / "scripts/install-host.sh")
        shutil.copy2(root_dir / "panebell.py", checkout / "panebell.py")
        stub_build = checkout / "scripts/build.sh"
        stub_build.write_text(
            '#!/bin/sh\nset -eu\nmkdir -p "$1/PaneBell.app/Contents/MacOS"\n'
            'printf "#!/bin/sh\\nexit 0\\n" > "$1/PaneBell.app/Contents/MacOS/PaneBell"\n'
            'chmod 755 "$1/PaneBell.app/Contents/MacOS/PaneBell"\n'
        )
        stub_build.chmod(0o755)
        local_home = self.base / "local_user"
        local_proj = local_home / "Sandbox/origami"
        local_proj.mkdir(parents=True)
        pb.tmux("new-session", "-d", "-s", "craft", "-c", str(local_proj))
        install_env = dict(
            os.environ,
            HOME=str(local_home),
            PANEBELL_APPS_DIR=str(local_home / "Applications"),
            PANEBELL_CONFIG=str(local_home / ".config/panebell/config.json"),
            PANEBELL_STATE_DIR=str(pb.BASE),
        )
        subprocess.run([str(checkout / "install.sh"), "--setup", "--claude", "--codex"], env=install_env, check=True)
        self.assertTrue((local_home / "Applications/PaneBell.app/Contents/MacOS/PaneBell").is_file())
        self.assertTrue((local_home / ".local/lib/panebell/panebell.py").is_file())
        local_cfg = json.loads((local_home / ".config/panebell/config.json").read_text())
        self.assertTrue(any(p["path"] == "~/Sandbox/origami" for p in local_cfg["projects"]))
        self.assertTrue((local_home / ".claude/settings.json").is_file())
        self.assertTrue((local_home / ".codex/config.toml").is_file())

    def test_console_snapshot_captures_tail_and_overlays_events(self):
        pane = self.open()["pane"]
        pb.emit(dict(id="wait-1", state="waiting", name="Paper Planes", summary="Approve build?",
                     session="sketch", path=str(self.a), pane=pane["key"]))
        pb.emit(dict(id="done-1", state="complete", name="Lantern Atlas", summary="3 entries checked.",
                     session="sketch", path=str(self.a), pane=pane["key"]))
        snap = pb.dispatch({"action": "console_snapshot"})
        self.assertTrue(snap["ok"])
        matched = next(p for p in snap["panes"] if p["key"] == pane["key"])
        self.assertEqual(matched["state"], "waiting")
        self.assertEqual(matched["summary"], "Approve build?")
        self.assertEqual(matched["task_id"], "tmux:" + pane["key"])
        self.assertEqual([c["id"] for c in snap["standalone_completions"]], ["done-1"])
        pb.dispatch({"action": "read", "id": "done-1"})
        snap2 = pb.dispatch({"action": "console_snapshot"})
        self.assertEqual(snap2["standalone_completions"], [])


if __name__ == "__main__":
    unittest.main()
