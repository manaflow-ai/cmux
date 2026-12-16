#!/usr/bin/env python3
"""chat-move-nightly-readback.py's CLI environment and its no-chat verdict.

Runs 46212427562 and 46204739404 (a display Mac) failed "CMV FAIL rig: no chat started on the copy: ... no acpmux
daemon at /tmp/acpmux-501/<hash>.sock": the copy's CLI ran with the step's environment and no CMUX_SOCKET_PATH, so it
never asked the copy's app (`agent.acpmux`) which daemon its chats use. The checks: the runner's ACPMUX_HOME,
ACPMUX_SOCKET and ACPMUX_SESSION_ID never reach the CLI; CMUX_SOCKET_PATH is the copy's control socket (given, else
its LSEnvironment CMUX_NEXT_SOCKET_PATH); no chat with the app answering is a product failure (exit 1) naming its
health checks, with no app answering it stays the rig's.
Run: python3 -I scripts/measure/tests/chat-move-nightly-readback.test.py
"""
import importlib.util
import itertools
import json
import os
import plistlib
import shlex
import socket
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmv", HERE.parent / "chat-move-nightly-readback.py")
cmv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmv)


def make_app(root: Path, lsenv: dict, bundle: str = "com.cmuxterm.app.nightly.side.chatmove") -> Path:
    app = root / "cmux chatmove.app"
    (app / "Contents" / "Resources" / "bin").mkdir(parents=True)
    (app / "Contents" / "Resources" / "bin" / "cmux").write_text("#!/bin/sh\n")
    with open(app / "Contents" / "Info.plist", "wb") as handle:
        plistlib.dump({"CFBundleIdentifier": bundle, "LSEnvironment": lsenv}, handle)
    return app


class CliEnv(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_the_persons_own_app_is_never_driven(self):
        # 2026-12-05: a run against /Applications/cmux NIGHTLY.app put its chats, machines and Bring Back toasts in
        # Leo's own app. Only a side copy (side-instance.sh's <original>.side-NAME-<hash>) is driven.
        for bundle in ("com.cmuxterm.app.nightly", "com.cmuxterm.app", ""):
            with self.subTest(bundle=bundle), tempfile.TemporaryDirectory() as tmp:
                app = make_app(Path(tmp), {}, bundle)
                with self.assertRaisesRegex(cmv.Rig, "not a side copy"):
                    cmv.cli_of(app)
        with tempfile.TemporaryDirectory() as tmp:
            app = make_app(Path(tmp), {}, "com.cmuxterm.app.nightly.side-movelat-3f9a1c")
            self.assertTrue(cmv.cli_of(app)[0].endswith("/cmux"))

    def test_runner_acpmux_names_never_reach_the_cli(self):
        app = make_app(self.root, {"CMUX_NEXT_SOCKET_PATH": "/side/control.sock", "ACPMUX_HOME": "/plist/home"})
        step = {"ACPMUX_HOME": "/Users/r/_work/_temp/acpmux-home", "ACPMUX_SOCKET": "/x.sock",
                "ACPMUX_SESSION_ID": "s1", "CMUX_CI_SIGNIN_FILE": "/secret", "PATH": "/usr/bin"}
        with mock.patch.dict(os.environ, step, clear=True):
            _, env = cmv.cli_of(app)
        for key in ("ACPMUX_HOME", "ACPMUX_SOCKET", "ACPMUX_SESSION_ID", "CMUX_CI_SIGNIN_FILE"):
            self.assertNotIn(key, env)
        self.assertEqual(env["PATH"], "/usr/bin")
        self.assertEqual(env["CMUX_BUNDLE_ID"], "com.cmuxterm.app.nightly.side.chatmove")

    def test_cli_reaches_the_copys_control_socket(self):
        app = make_app(self.root, {"CMUX_NEXT_SOCKET_PATH": "/side/control.sock"})
        with mock.patch.dict(os.environ, {"CMUX_SOCKET_PATH": "/runner/app.sock"}, clear=True):
            self.assertEqual(cmv.cli_of(app)[1]["CMUX_SOCKET_PATH"], "/side/control.sock")
            self.assertEqual(cmv.cli_of(app, "/given.sock")[1]["CMUX_SOCKET_PATH"], "/given.sock")


class NoChatVerdict(unittest.TestCase):
    def run_main(self, health_code, health):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        app = make_app(root, {"CMUX_NEXT_SOCKET_PATH": "/side/control.sock"})
        out = root / "out"
        # The copy has traded its refresh token (#68981's sign-in wait): the start is what fails here.
        out.mkdir()
        store = root / "token-store.json"
        store.write_text(json.dumps({"accessToken": "a"}))
        (out / "token-store-path").write_text(str(store))

        def fake_call(cli, env, words, timeout=660):
            if words[:2] == ["app", "health"]:
                return health_code, health, json.dumps(health)
            if words[0] == "version":
                return 0, {}, "cmux 1.0"
            return 1, {}, "cannot start the chat: no acpmux daemon at /tmp/acpmux-501/x.sock"

        argv = ["x", "--app", str(app), "--folder", str(root), "--out", str(out), "--control-socket", "/side/control.sock"]
        with mock.patch.object(cmv, "call", fake_call), mock.patch.object(cmv.time, "sleep"), \
                mock.patch.object(cmv.time, "monotonic", side_effect=itertools.count(0, 1000)), \
                mock.patch("sys.argv", argv), mock.patch("builtins.print"):
            code = cmv.main()
        return code, json.loads((out / "result.json").read_text())

    def test_app_answers_but_no_chat_is_the_products(self):
        health = {"ok": False, "checks": [{"name": "app", "ok": False, "reason": "acpmux.down", "detail": "no daemon"}]}
        code, receipt = self.run_main(1, health)
        self.assertEqual(code, 1)
        self.assertIn("acpmux.down", receipt["app_health"])

    def test_no_app_answering_is_the_rigs(self):
        code, receipt = self.run_main(3, {})
        self.assertEqual(code, 3)
        self.assertIn("no app answered", receipt["app_health"])


class TakenName(unittest.TestCase):
    """Run 46223607912: attempt 1 timed out on our side, the copy made the chat, the retry found its name taken."""

    def test_a_taken_name_is_the_chat_attempt_one_made(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        out = Path(tmp.name)
        calls = []

        def fake_call(cli, env, words, timeout=660):
            calls.append((words[:2], timeout))
            if words[:2] == ["agent", "list"]:
                return 0, {"agents": [{"name": "other", "id": "s1"}, {"name": "chat-move-readback", "id": "s2"}]}, "{}"
            if len([c for c in calls if c[0][0] == "chat"]) == 1:
                return 124, {}, f"timed out after {timeout:.0f}s"
            return 1, {}, '{"code":"chat.create_failed","message":"session name \\"chat-move-readback\\" is taken"}'

        receipt = {}
        with mock.patch.object(cmv, "call", fake_call), mock.patch.object(cmv.time, "sleep"), \
                mock.patch("builtins.print"):
            sid = cmv.start_chat("cmux", {}, "/f", out, receipt)
        self.assertEqual(sid, "s2")
        self.assertEqual(calls[0][1], cmv.FIRST_START_TIMEOUT_S)
        self.assertEqual([a["attempt"] for a in receipt["start_attempts"]], [1, 2])
        self.assertTrue((out / "start-1.json").is_file() and (out / "start-2.json").is_file())


# `chat new --json` as the copy answered in run 46231548372: the chat's id is result.chat.
CHAT_NEW = {"action": "chat.new", "origin": "agents", "schema_version": 1, "result": {
    "chat": "01a225f2-f95f-7605-9cf9-45762bbfaf8d", "harness": "claude", "name": "chat-move-readback-1",
    "opened": True, "prompt": {"prompt_id": "p1", "state": "accepted"}}}


class StartChat(unittest.TestCase):
    def start(self, answers, harness=""):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        calls = []

        def fake_call(cli, env, words, timeout=660):
            calls.append(words)
            answer = answers[min(len(calls), len(answers)) - 1]
            return 0, answer, json.dumps(answer)

        with mock.patch.object(cmv, "call", fake_call), mock.patch.object(cmv.time, "sleep"):
            try:
                return cmv.start_chat("cmux", {}, "/f", Path(tmp.name), {}, harness), calls
            except (cmv.NoChat, cmv.Rig) as none:
                return none, calls

    def test_the_installed_agent_is_named_at_the_start(self):
        # Cloud v2 moves only an agent family it runs: the .sh installs codex (model stub) and names it here.
        _, calls = self.start([CHAT_NEW], harness="codex")
        self.assertEqual(calls[0][calls[0].index("--harness") + 1], "codex")

    def test_no_harness_is_the_rigs_never_a_chief_chat(self):
        # Runs since 48209129703: a Chief chat failed every move "Cloud v2 does not run chief", read as a product red.
        none, calls = self.start([{"code": "chat.create_failed", "message": "no harnesses configured"}])
        self.assertIsInstance(none, cmv.Rig)
        self.assertNotIn("chief", [w for c in calls for w in c])

    def test_the_sh_installs_codex_on_the_stub_before_the_launch(self):
        sh = (HERE.parent / "chat-move-nightly-readback.sh").read_text()
        install = sh.index("acp harness install codex")
        self.assertLess(install, sh.index("codex-stub-home.py local"))
        self.assertLess(sh.index("acp harness add codex"), sh.index('"$side" launch "$name"'))
        self.assertLess(install, sh.index('"$side" launch "$name"'))
        self.assertEqual(sh.count('${harness:+--harness "$harness"}'), 2)

    def test_signed_in_wrapper_imports_the_cloud_fixture_before_launch(self):
        sh = (HERE.parent / "chat-move-nightly-readback.sh").read_text()
        imported = sh.index('codex-stub-home.py cloud-login "$app"')
        preflight = sh.index('if [[ -z "$local_only" ]] && ! prepare_cloud_codex; then')
        launch = sh.index('"$side" launch "$name"')
        self.assertLess(sh.rindex('eval "$("$side" cli-env "$name")"'), imported)
        self.assertLess(imported, preflight)
        self.assertLess(preflight, launch)
        self.assertIn("archive_report\n  exit 3", sh[preflight:launch])

    def test_the_chat_new_answer_names_the_chat(self):
        sid, calls = self.start([CHAT_NEW])
        self.assertEqual(sid, "01a225f2-f95f-7605-9cf9-45762bbfaf8d")
        self.assertEqual(len(calls), 1)

    def test_the_start_names_no_mode(self):
        # Run 47037385976: `--mode bypassPermissions` is the person's alone, refused on every try.
        _, calls = self.start([CHAT_NEW])
        self.assertNotIn("--mode", calls[0])

    def test_a_person_only_refusal_is_not_tried_again(self):
        refused = {"code": "chat.create_failed", "retryable": False, "message": (
            "cannot start the chat: mode bypassPermissions does not ask before it acts, so only the person starts "
            "a session in it: start it in cmux NEXT on cmux27")}
        none, calls = self.start([refused])
        self.assertIsInstance(none, cmv.NoChat)
        self.assertIn("the person's alone", str(none))
        self.assertEqual(len(calls), 1)

    def test_a_started_chat_with_no_id_is_not_started_again(self):
        bare = {"action": "chat.new", "result": {"opened": True}}
        none, calls = self.start([bare])
        self.assertIsInstance(none, cmv.NoChat)
        self.assertIn("no chat id", str(none))
        self.assertEqual(len(calls), 1)


class StartPlace(unittest.TestCase):
    """Run 46523868758: with cloud.autoCloud on the new chat starts on AutoCloud; the start read moved it to local."""

    def run_main(self, reads, start=None, seed=(0, {"reply": "ready"}, "ready"), complete=False):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        app = make_app(root, {"CMUX_NEXT_SOCKET_PATH": "/side/control.sock"})
        out = root / "out"
        out.mkdir()
        store = root / "token-store.json"
        store.write_text(json.dumps({"accessToken": "a"}))
        (out / "token-store-path").write_text(str(store))
        answers = iter(reads)
        moves = []

        def fake_move(cli, env, sid, frm, to, out, n, agent=False):
            by = "agent" if agent else "person"
            moves.append((frm, to, by))
            if complete:
                return {"ok": True, "status": "set" if to == "auto" else "already",
                        "answer_place": frm, "policy": "auto", "answered_ms": 1,
                        "read_back": to, "landed_ms": 2, "polls": 1}
            return {"ok": False, "why": "stop here"}

        def fake_call(cli, env, words, **kwargs):
            if words[:2] == ["chat", "wait"]:
                self.assertEqual(words, ["chat", "wait", "s1", "--timeout", "120s", "--json"])
                return seed
            if words[:2] == ["chat", "send"]:
                self.assertEqual(words[-1], "Reply with exactly: pong7.")
                return 0, {"reply": "pong7"}, "pong7"
            return 0, {}, "cmux 1.0"

        argv = ["x", "--app", str(app), "--folder", str(root), "--out", str(out)]
        with mock.patch.object(cmv, "call", fake_call), \
                mock.patch.object(cmv, "start_chat", start or (lambda *a: "s1")), \
                mock.patch.object(cmv, "bridge_of", lambda *a: ("/b", {"CMUX_CLOUD_V2_URL": "u", "ACPMUX_SOCKET": "/s"})), \
                mock.patch.object(cmv, "read_place", lambda *a: next(answers)), \
                mock.patch.object(cmv, "move", fake_move), \
                mock.patch.object(cmv.time, "sleep"), mock.patch("sys.argv", argv), mock.patch("builtins.print"):
            code = cmv.main()
        return code, json.loads((out / "result.json").read_text()), moves

    def test_a_chat_started_on_autocloud_is_moved_local_then_the_journey_runs(self):
        local = {"status": "already", "from": "local", "to": "local"}
        code, receipt, moves = self.run_main([
            ("moved", {"status": "moved", "from": "auto", "to": "local"}), ("moving", {}), ("already", local)])
        self.assertEqual(receipt["start_place"], "auto")
        self.assertEqual(receipt["start_read_tries"], 3)
        self.assertEqual(moves, [("local", "cloud", "person")])
        self.assertEqual(code, 1)  # the faked move stops it

    def test_a_chat_that_starts_local_reads_already(self):
        _, receipt, moves = self.run_main([("already", {"status": "already", "from": "local", "to": "local"})])
        self.assertTrue(receipt["seed_turn"]["ok"])
        self.assertEqual(receipt["start_place"], "local")
        self.assertEqual(moves, [("local", "cloud", "person")])

    def test_the_full_journey_includes_manual_moves_and_agent_policy_changes(self):
        code, receipt, moves = self.run_main([("already", {"from": "local"})], complete=True)
        self.assertEqual(code, 0)
        self.assertEqual(moves, [
            ("local", "cloud", "person"), ("cloud", "auto", "person"), ("auto", "local", "person"),
            ("local", "auto", "person"), ("auto", "cloud", "person"), ("cloud", "local", "person"),
            ("local", "auto", "agent"), ("auto", "local", "agent"),
        ])
        self.assertEqual(len(receipt["steps"]), 9)
        self.assertEqual(receipt["steps"][-2]["turn"], "local")
        self.assertTrue(receipt["steps"][-2]["ok"])

    def test_a_seed_turn_that_does_not_finish_stops_before_moving(self):
        code, receipt, moves = self.run_main([], seed=(3, {}, "the turn is still running"))
        self.assertEqual(code, 1)
        self.assertFalse(receipt["seed_turn"]["ok"])
        self.assertEqual(receipt["seed_turn"]["exit"], 3)
        self.assertEqual(moves, [])

    def test_a_chat_started_on_clouds_own_harness_is_the_rigs(self):
        # Run 48209129703: a runner user with no Claude Code or Codex; the copy's default harness was cloud-v2.
        def started(cli, env, folder, out, receipt, harness=""):
            receipt["start_harness"] = "cloud-v2"
            return "s1"

        code, receipt, moves = self.run_main([("already", {"status": "already", "from": "local", "to": "local"})], started)
        self.assertEqual(code, 3)
        self.assertEqual(receipt["start_harness"], "cloud-v2")
        self.assertEqual(moves, [])

    def test_a_refused_start_read_still_fails(self):
        code, receipt, moves = self.run_main([("exit 1: refused", {})])
        self.assertEqual(code, 1)
        self.assertEqual(moves, [])


class PauseResume(unittest.TestCase):
    """cmux#67127's verbs: the journey pauses and resumes its first AutoCloud chat, then a prompt must reply."""

    def run_it(self, answers):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        calls = []

        def fake_call(cli, env, words, timeout=660):
            calls.append(words)
            code, answer = answers[words[1]]
            return code, answer, json.dumps(answer)

        with mock.patch.object(cmv, "call", fake_call), mock.patch("builtins.print"):
            ok, steps = cmv.pause_resume("cmux", {}, "s1", Path(tmp.name))
        return ok, steps, calls

    def test_pause_resume_then_a_reply(self):
        ok, steps, calls = self.run_it({
            "pause": (0, {"status": "paused", "session_id": "s1", "machine": "m1", "vm": "vm1"}),
            "resume": (0, {"status": "resumed", "session_id": "s1", "machine": "m1", "vm": "vm1"}),
            "send": (0, {"reply": "resumed"})})
        self.assertTrue(ok)
        self.assertEqual([s["step"] for s in steps], ["pause", "resume", "turn after resume"])
        self.assertEqual(calls[0], ["chat", "pause", "s1", "--json"])
        self.assertEqual(steps[0]["machine"], "m1")

    def test_a_chat_on_no_machine_fails_the_pause(self):
        ok, steps, calls = self.run_it({
            "pause": (1, {"status": "not_on_machine", "session_id": "s1", "why": "row names no machine"})})
        self.assertFalse(ok)
        self.assertEqual(len(steps), 1)
        self.assertIn("row names no machine", steps[0]["why"])
        self.assertEqual(len(calls), 1)

    def test_no_reply_after_resume_fails(self):
        ok, steps, _ = self.run_it({
            "pause": (0, {"status": "paused"}), "resume": (0, {"status": "resumed"}),
            "send": (124, {})})
        self.assertFalse(ok)
        self.assertFalse(steps[-1]["ok"])


class Bridge(unittest.TestCase):
    """Run 48075780198: `cmux move` asked the app's Cloud v1 verbs #76577 removed (cloudListMachines unavailable, read
    as cloud.list_unread). Moves go through Cloud v2's `cmux-cloud-v2-bridge move --session SID --on cloud|local`."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.app = make_app(Path(self.tmp.name), {})
        self.cli = str(self.app / "Contents" / "Resources" / "bin" / "cmux")
        (Path(self.cli).parent / "cmux-cloud-v2-bridge").write_text("#!/bin/sh\n")

    def bridge(self, answer=None, code=0):
        token = {"access_token": "SECRET", "api_origin": "https://api.example/"}
        env = {"HOME": "/h", "CMUX_BUNDLE_ID": "com.x.side", "OPENAI_API_KEY": "k", "CMUX_CLOUD_V2_URL": "stale",
               "CMUX_CLOUD_V2_TOKEN_SEED": "SECRET", "CMUX_CLOUD_V2_CREDENTIALS_COMMAND": "inherited"}
        daemon = {"home": "/h/.acpmux/builds/com.x.side", "socket_path": "/h/.acpmux/builds/com.x.side/acpmux.sock"}
        with mock.patch.object(cmv, "app_acpmux", return_value=daemon), \
                mock.patch.object(cmv, "call", lambda *a, **k: (code, token if answer is None else answer, "SECRET")):
            return cmv.bridge_of(self.cli, env)

    def test_bridge_env_names_v2_the_token_command_and_the_copys_acpmux(self):
        path, env = self.bridge()
        self.assertTrue(path.endswith("bin/cmux-cloud-v2-bridge"))
        self.assertEqual(env["CMUX_CLOUD_V2_URL"], "https://api.example/v1/cloud/v2")
        self.assertEqual(json.loads(env["CMUX_CLOUD_V2_TOKEN_COMMAND"]), [self.cli, "--json", "auth", "token"])
        self.assertEqual(env["ACPMUX_SOCKET"], "/h/.acpmux/builds/com.x.side/acpmux.sock")
        self.assertNotIn("OPENAI_API_KEY", env)
        self.assertNotIn("SECRET", json.dumps(env))

    def test_standalone_bridge_gets_a_synthetic_codex_login_only(self):
        _, env = self.bridge()
        argv = json.loads(env["CMUX_CLOUD_V2_CREDENTIALS_COMMAND"])
        self.assertEqual(argv[-2:], [str(HERE.parent / "codex-stub-home.py"), "bridge-login"])
        codex = subprocess.run(argv, env={"CMUX_CLOUD_V2_AGENT": "codex", "OPENAI_API_KEY": "inherited"},
                               capture_output=True, text=True, check=True, timeout=5)
        login = json.loads(codex.stdout)["env"]
        self.assertEqual(set(login), {"CMUX_CHATGPT_ACCESS_TOKEN", "CMUX_CHATGPT_ACCOUNT_ID"})
        self.assertTrue(login["CMUX_CHATGPT_ACCESS_TOKEN"].endswith(".journeystub"))
        claude = subprocess.run(argv, env={"CMUX_CLOUD_V2_AGENT": "claude"}, capture_output=True, timeout=5)
        self.assertEqual((claude.returncode, claude.stdout), (1, b""))

    def test_bridge_uses_the_apps_daemon_even_when_job_home_differs(self):
        # The daemon may use its account home, a short socket alias, or a build-specific override.
        for daemon_socket in ("/account/build/acpmux.sock", "/tmp/acpmux-501/alias.sock"):
            with self.subTest(socket=daemon_socket), tempfile.TemporaryDirectory(dir="/tmp") as tmp:
                control = str(Path(tmp) / "app.sock")
                daemon = {"home": "/account/build", "socket_path": daemon_socket}
                requests = []
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
                    server.bind(control)
                    server.listen(1)
                    server.settimeout(5)

                    def serve():
                        conn, _ = server.accept()
                        with conn, conn.makefile("rb") as stream:
                            requests.append(json.loads(stream.readline()))
                            conn.sendall(json.dumps({"id": 1, "ok": True, "result": daemon}).encode() + b"\n")

                    worker = threading.Thread(target=serve, daemon=True)
                    worker.start()
                    env = {"HOME": "/job/" + "x" * 150, "CMUX_SOCKET_PATH": control,
                           "CMUX_BUNDLE_ID": "com.x.side"}
                    with mock.patch.object(cmv, "call", return_value=(0, {"api_origin": "https://api.example"}, "")):
                        _, bridged = cmv.bridge_of(self.cli, env)
                    worker.join(timeout=5)
                self.assertFalse(worker.is_alive())
                self.assertEqual(requests, [{"id": 1, "method": "agent.acpmux", "params": {}}])
                self.assertEqual(bridged["ACPMUX_HOME"], daemon["home"])
                self.assertEqual(bridged["ACPMUX_SOCKET"], daemon_socket)

    def test_unreachable_app_is_a_rig_failure_instead_of_a_guessed_daemon(self):
        with self.assertRaisesRegex(cmv.Rig, "cannot locate the copy's agent daemon"):
            cmv.app_acpmux({"CMUX_SOCKET_PATH": str(Path(self.tmp.name) / "missing.sock")})

    def test_no_api_origin_is_the_rigs_and_never_prints_the_token(self):
        with self.assertRaises(cmv.Rig) as caught:
            self.bridge(answer={"access_token": "SECRET"})
        self.assertNotIn("SECRET", str(caught.exception))

    def test_uninitialized_bridge_is_a_rig_failure(self):
        cmv.BRIDGE.clear()
        with self.assertRaisesRegex(cmv.Rig, "bridge was not initialized"):
            cmv.bridge_move("s1", "local")
        with self.assertRaisesRegex(cmv.Rig, "bridge was not initialized"):
            cmv.bridge_command("s1", "local")

    def read(self, place, code, answer, text=""):
        cmv.BRIDGE.update(path="/b", env={})
        asked = []

        def fake_call(cli, env, words, timeout=660):
            asked.append(words)
            return code, answer, text or json.dumps(answer)
        with mock.patch.object(cmv, "call", fake_call):
            got = cmv.read_place("cli", {}, "s1", place)
        self.assertEqual(asked, [["move", "--session", "s1", "--on", place, "--json"]])
        return got

    def test_already_reads_the_place(self):
        self.assertEqual(self.read("cloud", 0, {"status": "already", "place": "cloud"}), ("already", {"from": "cloud"}))

    def test_a_chat_never_moved_reads_local(self):
        refusal = {"error": {"message": "this chat has not been in Cloud"}}
        self.assertEqual(self.read("local", 1, refusal), ("already", {"from": "local"}))

    def test_a_move_made_by_the_read_is_moved(self):
        self.assertEqual(self.read("local", 0, {"status": "moved", "place": "local"}),
                         ("moved", {"from": "cloud", "to": "local"}))

    def test_a_refusal_is_not_a_place(self):
        status, read = self.read("cloud", 1, {"error": {"message": "nope"}})
        self.assertTrue(status.startswith("exit 1:"))
        self.assertEqual(read, {})

    def test_moved_body_keeps_the_old_shape(self):
        self.assertEqual(cmv.moved_body({"status": "moved", "place": "cloud"}, 0, "local", "cloud")["from"], "local")
        self.assertEqual(cmv.moved_body({"error": {"message": "why"}}, 1, "local", "cloud")["why"], "why")

    def test_codex_team_route_refusal_is_rig(self):
        body = {"error": {"code": "team-unreachable", "message": "no team model route reaches this machine"}}
        self.assertIn("team model route", cmv.rig_move_reason(body))

    def test_generic_move_refusal_is_still_product(self):
        self.assertEqual(cmv.rig_move_reason({"error": {"code": "move.failed", "message": "nope"}}), "")

    def test_team_route_failure_marks_the_move_as_rig(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(
                cmv, "bridge_move",
                return_value=(1, {"error": {"code": "team-unreachable", "message": "no team route"}}, "")):
            step = cmv.move("cli", {}, "s1", "local", "cloud", Path(tmp), 1)
        self.assertFalse(step["ok"])
        self.assertEqual(step["rig"], "no team route")

    def test_the_agent_runs_the_same_move(self):
        cmv.BRIDGE.update(path="/A b/cmux-cloud-v2-bridge", env={"CMUX_CLOUD_V2_URL": "u", "ACPMUX_SOCKET": "/s"})
        line = cmv.bridge_command("s1", "cloud")
        self.assertIn("'/A b/cmux-cloud-v2-bridge' move --session s1 --on cloud --json", line)
        self.assertIn("CMUX_CLOUD_V2_URL=u", line)

    def test_auto_sets_policy_without_relocating_the_chat(self):
        for frm in ("local", "cloud"):
            for policy, place, ok in (("auto", frm, True), ("here", frm, False), ("auto", "elsewhere", False)):
                answer = {"status": "set", "place": place, "policy": policy}
                with self.subTest(frm=frm, policy=policy, place=place), tempfile.TemporaryDirectory() as tmp, \
                        mock.patch.object(cmv, "bridge_move", return_value=(0, answer, json.dumps(answer))), \
                        mock.patch.object(cmv, "read_place") as read:
                    step = cmv.move("cli", {}, "s1", frm, "auto", Path(tmp), 1)
                    self.assertEqual(step["ok"], ok)
                    self.assertEqual((step["answer_place"], step["policy"]), (place, policy))
                    read.assert_not_called()

    def test_an_explicit_move_from_auto_checks_the_resulting_policy(self):
        for to, expected in (("local", "here"), ("cloud", "auto")):
            for policy in (expected, "cloud"):
                answer = {"status": "moved", "place": to, "policy": policy}
                with self.subTest(to=to, policy=policy), tempfile.TemporaryDirectory() as tmp, \
                        mock.patch.object(cmv, "bridge_move", return_value=(0, answer, json.dumps(answer))), \
                        mock.patch.object(cmv, "read_place", return_value=("already", {"from": to})):
                    step = cmv.move("cli", {}, "s1", "auto", to, Path(tmp), 1)
                self.assertEqual(step["ok"], policy == expected)

    def test_agent_shell_reply_and_followup_use_their_own_turns(self):
        fixture = HERE.parents[2] / "tests/fixtures/model-stub/model_stub.py"
        spec = importlib.util.spec_from_file_location("model_stub", fixture)
        model = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(model)
        stub = model.Stub(model.load_script(str(HERE.parent / "cloud-move-matrix-stub.json")), "cmm", None)
        cmv.BRIDGE.update(path="/A b/cmux-cloud-v2-bridge", env={"ACPMUX_SOCKET": "/side/s"})
        history = []

        def user_message(*texts):
            history.append({"type": "message", "role": "user", "content": [
                {"type": "input_text", "text": text} for text in texts
            ]})

        def stub_step():
            results = model.openai_results({"input": history})
            _, step, values, _ = stub.step(results, ["exec_command"])
            return step, values

        def fake_call(cli, env, words, **kwargs):
            user_message(words[-1])
            step, values = stub_step()
            tool = model.openai_tool_call(step, ["exec_command"], "cmm", values)
            args = shlex.split(json.loads(tool["arguments"])["cmd"])
            self.assertEqual(args, ["env", "ACPMUX_SOCKET=/side/s", "/A b/cmux-cloud-v2-bridge",
                                    "move", "--session", "s1", "--on", "auto", "--json"])
            result = json.dumps({"status": "set", "place": "local", "policy": "auto"})
            history.append({"type": "function_call_output", "call_id": "move",
                            "output": f"Process exited with code 0\nOutput:\n{result}"})
            step, values = stub_step()
            answer = {"data": {"reply": model.render(step["text"], "cmm", values)}}
            return 0, answer, json.dumps(answer)

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(cmv, "call", side_effect=fake_call):
            step = cmv.move("cli", {}, "s1", "local", "auto", Path(tmp), 1, agent=True)
        self.assertTrue(step["ok"])
        self.assertEqual(step["by"], "agent")

        user_message("Reply with exactly: pong7.", "<environment_context>the chat is local</environment_context>")
        reply, values = stub_step()
        self.assertEqual(model.render(reply["text"], "cmm", values), "pong7")


class ReadbackMachines(unittest.TestCase):
    """2026-12-11: each run's move to Cloud left the Cloud v2 machine it landed on (ten machines holding only
    chat-move-readback chats, 6 to 29 h old), and with the move matrix's leftovers the production probe account hit its
    80-machine limit: the cmux VM journey's capacity preflight went red (run 48857611300). A run deletes the machines
    that hold only its chats: earlier runs' once older than any run, and its own at its end."""

    NOW = 1_800_000_000.0

    def rows(self):
        iso = lambda s: time_iso(self.NOW - s)
        machines = [
            {"machine_id": "m_old", "created_at": iso(5 * 3600)},
            {"machine_id": "m_old_kept", "created_at": iso(5 * 3600), "keep": True},
            {"machine_id": "m_old_mixed", "created_at": iso(5 * 3600)},
            {"machine_id": "m_old_other", "created_at": iso(5 * 3600)},
            {"machine_id": "m_old_no_chat", "created_at": iso(5 * 3600)},
            {"machine_id": "m_young_other_run", "created_at": iso(1800)},
            {"machine_id": "m_this_run", "created_at": iso(60)},
        ]
        chats = [
            {"machine_id": "m_old", "title": "chat-move-readback"},
            {"machine_id": "m_old_kept", "title": "chat-move-readback"},
            {"machine_id": "m_old_mixed", "title": "chat-move-readback"},
            {"machine_id": "m_old_mixed", "title": "a person's chat"},
            {"machine_id": "m_old_other", "title": "cmm-1-codex-clean"},
            {"machine_id": "m_young_other_run", "title": "chat-move-readback"},
            {"machine_id": "m_this_run", "title": "chat-move-readback"},
        ]
        return machines, chats

    def test_picks_only_machines_holding_only_this_rigs_chats(self):
        machines, chats = self.rows()
        self.assertEqual(cmv.readback_machines(machines, chats, self.NOW), ["m_old"])
        self.assertEqual(cmv.readback_machines(machines, chats, self.NOW, since=self.NOW - 600),
                         ["m_old", "m_this_run"])
        self.assertEqual(cmv.readback_machines(machines, None, self.NOW), [])  # chats unread: delete nothing

    def test_a_run_deletes_old_leftovers_first_and_its_own_machine_at_the_end(self):
        machines, chats = self.rows()
        calls = []

        def fake_call(cli, env, words, **kwargs):
            calls.append(words)
            if words[:3] == ["cloud", "machines", "list"]:
                return 0, {"machines": machines}, ""
            if words[:2] == ["cloud", "chats"]:
                return 0, {"chats": chats}, ""
            if words[:3] == ["cloud", "machines", "delete"]:
                machines[:] = [m for m in machines if m["machine_id"] != words[words.index("--machine") + 1]]
                return 0, {}, ""
            if words[:2] == ["chat", "wait"]:
                return 0, {"reply": "ready"}, "ready"
            return 0, {}, "cmux 1.0"

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        app = make_app(root, {"CMUX_NEXT_SOCKET_PATH": "/side/control.sock"})
        out = root / "out"
        out.mkdir()
        store = root / "token-store.json"
        store.write_text(json.dumps({"accessToken": "a"}))
        (out / "token-store-path").write_text(str(store))
        clock = iter(itertools.chain([self.NOW - 600], itertools.repeat(self.NOW)))
        argv = ["x", "--app", str(app), "--folder", str(root), "--out", str(out)]
        with mock.patch.object(cmv, "call", fake_call), \
                mock.patch.object(cmv, "start_chat", lambda *a: "s1"), \
                mock.patch.object(cmv, "bridge_of", lambda *a: ("/b", {"CMUX_CLOUD_V2_URL": "u", "ACPMUX_SOCKET": "/s"})), \
                mock.patch.object(cmv, "read_place", lambda *a: ("already", {"from": "local"})), \
                mock.patch.object(cmv, "move", lambda *a, **k: {"ok": False, "why": "stop here"}), \
                mock.patch.object(cmv.time, "time", lambda: next(clock)), \
                mock.patch.object(cmv.time, "sleep"), mock.patch("sys.argv", argv), mock.patch("builtins.print"):
            code = cmv.main()
        self.assertEqual(code, 1)
        deleted = [w[w.index("--machine") + 1] for w in calls if w[:3] == ["cloud", "machines", "delete"]]
        self.assertEqual(deleted, ["m_old", "m_this_run"])
        receipt = json.loads((out / "result.json").read_text())
        self.assertEqual(receipt["machines_before"]["deleted"], 1)
        self.assertEqual(receipt["machines_after"]["deleted"], 1)


def time_iso(epoch: float) -> str:
    import datetime as dt
    return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).isoformat().replace("+00:00", "Z")


if __name__ == "__main__":
    unittest.main()
