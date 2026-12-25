"""Preserve the New Tab acceptance budget while allowing the CLI to explain a refusal."""
from concurrent.futures import ThreadPoolExecutor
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


class SignedSmokeProfile(unittest.TestCase):
    def test_canary_only_isolates_the_app_and_cli_and_keeps_the_host_crash_check(self):
        import shutil
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "test.app"
            bin_dir = app / "Contents/Resources/bin"
            bin_dir.mkdir(parents=True)
            exe = app / "Contents/MacOS/test"
            exe.parent.mkdir(parents=True)
            scripts = root / "scripts"
            for name in ("ci/lib/signing-runtime-guard.sh", "lib/stop-cmux-tui-owners.sh"):
                (scripts / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / "scripts" / name, scripts / name)
            # Replace macOS plist and architecture tools, never the profile or credential guard.
            def executable(path, text):
                path.write_text("#!/bin/bash\nset -eu\n" + text)
                path.chmod(0o755)

            executable(root / "plist", "echo test")
            executable(root / "lipo", "exit 0")
            smoke = scripts / "smoke-signed-app-cli.sh"
            smoke.write_text((ROOT / "scripts" / smoke.name).read_text().replace("/usr/libexec/PlistBuddy", "plist"))
            fake = root / "cmux-tui/crates/acpmux/tests/fake_agent.py"
            fake.parent.mkdir(parents=True)
            fake.touch()
            (scripts / "cmux-next").mkdir()
            (scripts / "cmux-next/signed-app-canary-checks.py").write_text("pass\n")
            record = """test -z "${GITHUB_TOKEN:-}"
echo "$HOME|${CFFIXED_USER_HOME:-}|$TMPDIR|${CMUX_NEXT_STATE_ROOT:-}|${CMUX_TUI_STATE_DIR:-}" >>"$TRACE"
"""
            executable(bin_dir / "cmux", record + """
case "$*" in
  *--version) echo "${0##*/} 1" ;;
  *) echo '{"ok":true}' ;;
esac
""")
            for alias in ("cmux-tui", "acpmux"):
                (bin_dir / alias).symlink_to("cmux")
            executable(exe, record + """
if [[ -n "${REPORT:-}" ]]; then
  # Test filesystems may give the launch marker and report identical mtimes.
  python3 -c 'import os,sys,time; p=sys.argv[1]; open(p,"w").close(); os.utime(p,(time.time(),time.time()+1))' "$REPORT"
fi
exec python3 -c 'import os, socket, time; s=socket.socket(socket.AF_UNIX); s.bind(os.environ["CMUX_NEXT_SOCKET_PATH"]); time.sleep(10)'
""")
            # A late writer left the private home nonempty after the journey passed (job 151235573630).
            executable(root / "rm", """
if [[ "${2:-}" == /tmp/cmux-cli-smoke.* && -d "$2/home" ]]; then
  echo attempt >>"$TRACE.rm"
  if [[ "${STUCK:-}" || ! -f "$2/home/late" ]]; then
    touch "$2/home/late"
    echo "Directory not empty" >&2
    exit 1
  fi
fi
exec /bin/rm "$@"
""")
            cases = (([], "plain"), (["--canary"], "retry"), (["--canary"], "stuck"), (["--canary"], "crash"))
            prepared = []
            for flags, mode in cases:
                case_home = root / f"home-{mode}"
                reports = case_home / "Library/Logs/DiagnosticReports"
                reports.mkdir(parents=True)
                case_home_str = str(case_home)
                trace = root / f"trace-{mode}"
                attempts = root / f"trace-{mode}.rm"
                attempts.write_text("")
                trace.write_text("")
                env = dict(PATH=f"{tmp}:{os.environ['PATH']}", HOME=case_home_str, TMPDIR=case_home_str,
                           TRACE=str(trace), CMUX_NEXT_STATE_ROOT=case_home_str, CMUX_TUI_STATE_DIR=case_home_str,
                           GITHUB_TOKEN="fixture", CMUX_CLI_SMOKE_CANARY_SECONDS="0",
                           CMUX_CLI_SMOKE_SOCKET_TIMEOUT_SECONDS="3", STUCK="1" if mode == "stuck" else "")
                if mode == "crash":
                    env["REPORT"] = str(reports / "test.ips")
                prepared.append((flags, mode, case_home_str, trace, attempts, env))

            def run_case(item):
                flags, _mode, _home_str, _trace, _attempts, env = item
                return subprocess.run(["bash", smoke, app, *flags], env=env, text=True,
                                      capture_output=True, timeout=10)

            with ThreadPoolExecutor(max_workers=len(prepared)) as pool:
                results = list(pool.map(run_case, prepared))

            for flags, _mode, _home_str, trace, _attempts, _env in prepared:
                if flags:
                    for line in set(trace.read_text().splitlines()):
                        home_path = Path(line.split("|", 1)[0])
                        if home_path.exists() and home_path.parent.name.startswith("cmux-cli-smoke."):
                            self.addCleanup(shutil.rmtree, home_path.parent, True)

            for (flags, mode, case_home_str, trace, attempts, _env), result in zip(prepared, results):
                log = result.stdout + result.stderr
                profiles = set(trace.read_text().splitlines())
                self.assertEqual(len(profiles), 1, log)
                home, fixed, scratch, state, owner = profiles.pop().split("|")
                if flags:
                    self.assertNotEqual(home, case_home_str, log)
                    self.assertEqual((state, owner), ("", ""))
                    self.assertEqual(home, fixed)
                    self.assertNotEqual(scratch, case_home_str)
                    self.assertEqual(Path(home).parent, Path(scratch).parent)
                    if Path(home).exists():
                        self.assertRegex(home, r"^/tmp/cmux-cli-smoke\.[a-zA-Z0-9]{6}/home$")
                    if mode == "stuck":
                        self.assertIn("Directory not empty", log)
                        self.assertNotEqual(result.returncode, 0, log)
                        self.assertEqual(len(attempts.read_text().splitlines()), 4)
                        continue
                    self.assertEqual(result.returncode, int(mode == "crash"), log)
                    self.assertEqual(len(attempts.read_text().splitlines()), 2)
                    self.assertFalse(Path(home).exists())
                    if mode == "crash":
                        self.assertIn("a crash report was written", log)
                else:
                    self.assertEqual(
                        [home, fixed, scratch, state, owner],
                        [case_home_str, "", case_home_str, case_home_str, case_home_str],
                    )
                    self.assertEqual(result.returncode, 0, log)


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
