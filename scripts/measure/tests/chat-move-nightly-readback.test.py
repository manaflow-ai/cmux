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
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmv", HERE.parent / "chat-move-nightly-readback.py")
cmv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmv)


def make_app(root: Path, lsenv: dict) -> Path:
    app = root / "cmux chatmove.app"
    (app / "Contents" / "Resources" / "bin").mkdir(parents=True)
    (app / "Contents" / "Resources" / "bin" / "cmux").write_text("#!/bin/sh\n")
    with open(app / "Contents" / "Info.plist", "wb") as handle:
        plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.side.chatmove", "LSEnvironment": lsenv}, handle)
    return app


class CliEnv(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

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
    def start(self, answers):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        calls = []

        def fake_call(cli, env, words, timeout=660):
            calls.append(words)
            answer = answers[min(len(calls), len(answers)) - 1]
            return 0, answer, json.dumps(answer)

        with mock.patch.object(cmv, "call", fake_call), mock.patch.object(cmv.time, "sleep"):
            try:
                return cmv.start_chat("cmux", {}, "/f", Path(tmp.name), {}), calls
            except cmv.NoChat as none:
                return none, calls

    def test_the_chat_new_answer_names_the_chat(self):
        sid, calls = self.start([CHAT_NEW])
        self.assertEqual(sid, "01a225f2-f95f-7605-9cf9-45762bbfaf8d")
        self.assertEqual(len(calls), 1)

    def test_a_started_chat_with_no_id_is_not_started_again(self):
        bare = {"action": "chat.new", "result": {"opened": True}}
        none, calls = self.start([bare])
        self.assertIsInstance(none, cmv.NoChat)
        self.assertIn("no chat id", str(none))
        self.assertEqual(len(calls), 1)

    def test_chief_fallback_and_mode_refusal_retry_without_mode(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        calls = []

        def fake_call(cli, env, words, timeout=660):
            calls.append(list(words))
            if len(calls) == 1:
                err = {"code": "chat.create_failed", "message": "cannot start the chat: no harnesses configured",
                       "retryable": False}
                return 3, err, json.dumps(err)
            return 0, CHAT_NEW, json.dumps(CHAT_NEW)

        with mock.patch.object(cmv, "call", fake_call), mock.patch.object(cmv.time, "sleep"), \
                mock.patch("builtins.print"):
            sid = cmv.start_chat("cmux", {}, "/f", Path(tmp.name), {})
        self.assertEqual(sid, "01a225f2-f95f-7605-9cf9-45762bbfaf8d")
        self.assertEqual(len(calls), 2)
        self.assertIn("--mode", calls[0])
        self.assertIn("--harness", calls[1])
        self.assertIn("chief", calls[1])
        self.assertNotIn("--mode", calls[1])

    def test_non_retryable_create_failure_stops_without_retrying(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        calls = []

        def fake_call(cli, env, words, timeout=660):
            calls.append(list(words))
            err = {"code": "chat.create_failed", "message": "fatal setup error", "retryable": False}
            return 3, err, json.dumps(err)

        with mock.patch.object(cmv, "call", fake_call), mock.patch.object(cmv.time, "sleep"), \
                mock.patch.object(cmv, "diagnose"), mock.patch("builtins.print"):
            with self.assertRaises(cmv.NoChat) as ctx:
                cmv.start_chat("cmux", {}, "/f", Path(tmp.name), {})
        self.assertIn("fatal setup error", str(ctx.exception))
        self.assertEqual(len(calls), 1)


class StartPlace(unittest.TestCase):
    """Run 46523868758: with cloud.autoCloud on the new chat starts on AutoCloud; the start read moved it to local."""

    def run_main(self, reads):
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
            moves.append((frm, to))
            return {"ok": False, "why": "stop here"}

        argv = ["x", "--app", str(app), "--folder", str(root), "--out", str(out)]
        with mock.patch.object(cmv, "call", lambda *a, **k: (0, {}, "cmux 1.0")), \
                mock.patch.object(cmv, "start_chat", lambda *a: "s1"), \
                mock.patch.object(cmv, "read_place", lambda *a: next(answers)), \
                mock.patch.object(cmv, "move", fake_move), mock.patch.object(cmv, "DIRECTIONS", [("local", "cloud")]), \
                mock.patch.object(cmv.time, "sleep"), mock.patch("sys.argv", argv), mock.patch("builtins.print"):
            code = cmv.main()
        return code, json.loads((out / "result.json").read_text()), moves

    def test_a_chat_started_on_autocloud_is_moved_local_then_the_journey_runs(self):
        local = {"status": "already", "from": "local", "to": "local"}
        code, receipt, moves = self.run_main([
            ("moved", {"status": "moved", "from": "auto", "to": "local"}), ("moving", {}), ("already", local)])
        self.assertEqual(receipt["start_place"], "auto")
        self.assertEqual(receipt["start_read_tries"], 3)
        self.assertEqual(moves, [("local", "cloud")])
        self.assertEqual(code, 1)  # the faked move stops it

    def test_a_chat_that_starts_local_reads_already(self):
        _, receipt, moves = self.run_main([("already", {"status": "already", "from": "local", "to": "local"})])
        self.assertEqual(receipt["start_place"], "local")
        self.assertEqual(moves, [("local", "cloud")])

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
            "send": (0, {"text": "resumed"})})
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


if __name__ == "__main__":
    unittest.main()
