"""Preserve the New Tab acceptance budget while allowing the CLI to explain a refusal."""
from contextlib import redirect_stderr
from io import StringIO
from pathlib import Path
import os
import runpy
import subprocess
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CANARY = runpy.run_path(str(ROOT / "scripts/cmux-next/signed-app-canary-checks.py"))


class Deadline(unittest.TestCase):
    def test_success_keeps_existing_budget(self):
        with mock.patch.object(time, "monotonic", side_effect=[0, 1]), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            CANARY["new_page"]("cmux", "socket")
        self.assertEqual(run.call_args.kwargs["timeout"], 55)
        self.assertIn("--json", run.call_args.args[0])

    def test_new_page_uses_only_the_private_app_context(self):
        ambient = {key: "other-session" for key in (
            "CMUX_WORKSPACE_ID", "CMUX_SURFACE_ID", "CMUX_TAB_ID", "CMUX_PANEL_ID",
            "CMUX_SOCKET_PASSWORD", "CMUX_TUI_SOCKET", "CMUX_TAG", "CMUX_BUNDLE_ID",
            "CMUX_SOCKET_PATH")}
        ambient["PATH"] = "/bin"
        with mock.patch.dict(os.environ, ambient, clear=True), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            CANARY["new_page"]("cmux", "private.sock")
            self.assertEqual(os.environ["CMUX_SOCKET_PATH"], "other-session")
        self.assertEqual(run.call_args.kwargs["env"], {"PATH": "/bin", "CMUX_SOCKET_PATH": "private.sock"})

    def test_slow_success_fails(self):
        with mock.patch.object(time, "monotonic", side_effect=[0, 31]), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")):
            with self.assertRaisesRegex(CANARY["Failed"], "budget 30s"):
                CANARY["new_page"]("cmux", "socket")

    def test_refusal_is_preserved(self):
        with mock.patch.object(time, "monotonic", side_effect=[0, 45]), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], 1, '{"not_run_waited_ms":45000}', "generic error")):
            with self.assertRaisesRegex(CANARY["Failed"], "not_run_waited_ms"):
                CANARY["new_page"]("cmux", "socket")

    def test_hung_subprocess_still_times_out(self):
        with mock.patch.object(time, "monotonic", return_value=0), mock.patch.object(
                subprocess, "run", side_effect=subprocess.TimeoutExpired(["cmux"], 55)):
            with self.assertRaises(subprocess.TimeoutExpired):
                CANARY["new_page"]("cmux", "socket")

    def test_failed_canary_samples_the_live_app_before_teardown(self):
        shell = (ROOT / "scripts/smoke-signed-app-cli.sh").read_text(encoding="utf-8")
        block = shell.split('STEP="canary: window, New Tab, agent prompt"', 1)[1]
        block = block.split('STEP="canary: ${CANARY_SECONDS}s with no crash"', 1)[0]
        self.assertIn('kill -0 "$APP_PID"', block)
        self.assertLess(block.index('/usr/bin/sample "$APP_PID"'), block.index('fail "a canary check failed"'))


class DaemonRefusal(unittest.TestCase):
    def test_visible_window_then_not_run_preserves_first_error(self):
        # As in run 49126232677, the window is visible and the CLI refuses
        # New Tab before starting the agent. The app can exit before the probe.
        initial = {"result": {"topology": {"windows": [{"visible": True, "id": "test"}],
                                          "daemon_state": "connecting"}}}
        final = {"result": {"topology": {"daemon_state": "failed",
                                        "daemon_failure": "cmux-tui server ensure failed: private-path"}}}
        busy = {"result": {"topology": {"daemon_state": "failed", "daemon_failure":
                'cmux-tui server ensure failed: exit 3: private-path\n{"code":"server.busy","message":"private-path"}'}}}
        refusal = '{"code":"unavailable","data":{"not_run":true,"not_run_waited_ms":45009}}'
        for reply, expected in ((busy, "daemon_state=failed daemon_failure=ensure_failed ensure_code=server.busy"),
                                (final, "daemon_state=failed daemon_failure=ensure_failed"),
                                (ConnectionError("private-path"), "snapshot unavailable")):
            errors = StringIO()
            client = mock.Mock()
            client.return_value.call.side_effect = [initial, initial, reply]
            with (self.subTest(expected=expected), redirect_stderr(errors),
                  mock.patch.dict(CANARY["main"].__globals__, Client=client),
                  mock.patch.object(subprocess, "run",
                                    return_value=subprocess.CompletedProcess([], 1, refusal, "")) as cli):
                result = CANARY["main"](["--socket", "s.sock", "--cli", "cmux", "--acpmux-home", "acp",
                                         "--harness", "test", "--cwd", "."])
                self.assertEqual(result, 1)
                cli.assert_called_once()
                self.assertEqual(cli.call_args.args[0][-2:], ["tab", "new-page"])
                self.assertEqual(client.call_args, mock.call("s.sock", timeout=1))
                self.assertIn("before New Tab: daemon_state=connecting", errors.getvalue())
                self.assertIn("after New Tab failure: " + expected, errors.getvalue())
                self.assertIn(refusal, errors.getvalue())
                self.assertNotIn("private-path", errors.getvalue())

    def test_ensure_code_is_allowlisted_and_not_taken_from_the_message(self):
        for detail, code in (
                ('{"code":"server.different_state","message":"private-path"}', "server.different_state"),
                ('{"code":"private-path","message":"server.busy"}', "other"),
                ('{"code":["private-path"]}', "other"),
                ('{"code":"server.busy"}\n{"bad json"', "other"),
                ('private-path', "other")):
            with self.subTest(code=code):
                failure = "cmux-tui server ensure failed: exit 1: " + detail
                result = CANARY["daemon_status"]({"topology": {"daemon_state": "failed", "daemon_failure": failure}})
                self.assertEqual(result, "daemon_state=failed daemon_failure=ensure_failed ensure_code=" + code)


class AgentCompletion(unittest.TestCase):
    def run_turn(self, answer):
        acp = mock.Mock()
        prompt = CANARY["PROMPT"]
        def call(method, params=None, **kwargs):
            return {
                "_acpmux/status": {"ready": True},
                "_acpmux/reload_config": {},
                "acp.trust.set": {},
                "session/new": {"sessionId": "test-session"},
                "session/prompt": answer,
                "_acpmux/events": {"events": [{"msg": {"update": {
                    "sessionUpdate": "agent_message_chunk", "content": {"text": prompt}}}}]},
            }[method]
        acp.call.side_effect = call
        with mock.patch.object(CANARY["soak"], "Acpmux", return_value=acp):
            return CANARY["agent_turn"]("/tmp/canary-test", "fake", "/tmp", 1)

    def test_complete_turn_with_echo_passes(self):
        self.assertEqual(self.run_turn({"stopReason": "end_turn"}), "test-session")

    def test_partial_echo_cannot_hide_a_failed_or_missing_completion(self):
        for answer in (None, {}, {"stopReason": "cancelled"}, {"stopReason": "max_tokens"},
                       {"error": {"message": "socket closed"}}):
            with self.subTest(answer=answer), self.assertRaises(CANARY["Failed"]):
                self.run_turn(answer)


if __name__ == "__main__":
    unittest.main()
