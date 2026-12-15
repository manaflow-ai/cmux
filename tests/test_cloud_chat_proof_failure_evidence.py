#!/usr/bin/env python3
"""cloud-chat-proof.py says why a Cloud start failed, without the prompt.

The CLI's start-chat error names the command to run again, and that command carries the whole
prompt, the caller's context included, so #35079 left every start-chat error out of the evidence.
Then a machine that never connected (published runs 41816691332 and 41821180871) failed with
empty stdout and stderr. This runs the proof against a fake app CLI and a fake `log` tool and
checks that the evidence keeps the error's code and message and never the prompt. Since #75040 the start is Cloud
v2's (`cmux-cloud-v2-bridge cloud start-chat`), whose refusal is a JSON object on stdout.
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROOF = ROOT / "scripts/cmux-next/cloud-chat-proof.py"
CONTEXT = "caller-context-7f3a"

FAKE_CMUX = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
state = Path(os.environ["FAKE_STATE"])
words = sys.argv[1:]
verb = " ".join(words[:2])
if words == ["app", "identify", "--json"]:
    print(json.dumps({"result": {"pid": 1, "app_bundle_path": os.environ["FAKE_APP"]}}))
elif words == ["app", "call", "auth.status", "--json"]:
    print(json.dumps({"result": {"signed_in": True, "backend": "https://cloud-api-staging.cmux.dev",
                                   "cloud_environment": "staging"}}))
elif words == ["app", "quit", "--json"]:
    print(json.dumps({"result": {"quitting": True}}))
elif verb == "cloud list-machines":
    print(json.dumps({"account": {"signed_in": True}, "machines": []}))
elif verb == "vm token":
    print(json.dumps({"ok": True}))
elif verb == "cloud start-chat":
    sys.exit("Cloud v1 start-chat is off (#75040); the proof must not drive it")
elif verb == "app call":
    assert words[2] == "cloud.machines", words
    print(json.dumps({"link_route": "native", "last_error": None, "machines": [
        {"id": "m-1", "title": "ccp-test", "status": "running", "stage": "failed",
         "stage_detail": "link_token refused: auth.forbidden", "link_ended_detail": "Bearer abcdef123456", "secret_field": "x"},
        {"id": "m-2", "title": "someone else", "stage_detail": "not ours"}]}))
elif verb == "cloud kill-machine":
    sys.stderr.write(json.dumps({"code": "cloud.machine.not_found", "message": "no machine m-1"}) + "\n")
    sys.exit(1)
elif verb == "cloud exec":
    print(json.dumps({"result": {"exit_code": 0, "stdout": ""}}))
else:
    sys.exit(2)
'''

# Cloud v2's command line (#75040): a refusal is `{"ok":false,"error":{...}}` on stdout, and this one names the prompt.
FAKE_BRIDGE = r'''#!/usr/bin/env python3
import json, os, sys
words = sys.argv[1:]
assert words[0] == "cloud", words
assert json.loads(os.environ["CMUX_CLOUD_V2_TOKEN_COMMAND"])[1:] == ["--json", "auth", "token"]
if words[1] == "start-chat":
    prompt = words[words.index("--prompt") + 1]
    print(json.dumps({"ok": False, "error": {"code": "chat.start_failed", "message":
        "machine m-1 never answered; the chat (" + prompt + ") was not sent",
        "details": {"machine_id": "m-1", "prompt": prompt}}}))
    sys.exit(1)
if words[1] == "chats":
    print(json.dumps({"chats": [{"thread_id": "t-1", "machine_id": "m-1", "title": "ccp-test"},
                                {"thread_id": "t-2", "machine_id": "m-2", "title": "someone else"}]}))
    sys.exit(0)
if words[1:3] == ["machines", "list"]:
    print(json.dumps({"machines": []}))
    sys.exit(0)
if words[1:3] == ["machines", "delete"]:
    assert words[3] == "m-1", words
    print(json.dumps({"ok": False, "error": {"code": "machine.not_found", "message": "no machine m-1"}}))
    sys.exit(5)
sys.exit(2)
'''

FAKE_LOG = r'''#!/usr/bin/env python3
import sys
assert sys.argv[1] == "show", sys.argv
assert "cloud.link" in sys.argv[sys.argv.index("--predicate") + 1]
assert '"cloud.native"' in sys.argv[sys.argv.index("--predicate") + 1], sys.argv
assert "--info" in sys.argv, sys.argv
import re
assert re.fullmatch(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d", sys.argv[sys.argv.index("--start") + 1]), sys.argv
assert "--last" not in sys.argv, sys.argv
print("2026-11-04 11:31:02.1 Df cmux[1:2] [com.cmuxterm.app.next:cloud.link] legacy connect m-1: daemon start")
print("2026-11-04 11:31:03.1 Df cmux[1:2] [com.cmuxterm.app.next:cloud.hub] sent caller-context-7f3a")
print("2026-11-04 11:31:04.1 Df cmux[1:2] [com.cmuxterm.app.next:cloud.hub] token=abcdef123456")
'''

FAKE_OPEN = r'''#!/bin/sh
printf '%s\n' "$@" > "$FAKE_OPEN_ARGS"
exit 0
'''


class CloudChatProofFailureEvidenceTests(unittest.TestCase):
    def test_failed_v2_start_keeps_error_without_prompt(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            app = tmp_path / "cmux NEXT DEV.app"
            cli = app / "Contents/Resources/bin/cmux"
            cli.parent.mkdir(parents=True)
            cli.write_text(FAKE_CMUX)
            cli.chmod(0o755)
            bridge = cli.parent / "cmux-cloud-v2-bridge"
            bridge.write_text(FAKE_BRIDGE)
            bridge.chmod(0o755)
            log_tool = tmp_path / "log"
            log_tool.write_text(FAKE_LOG)
            log_tool.chmod(0o755)
            open_tool = tmp_path / "open"
            open_tool.write_text(FAKE_OPEN)
            open_tool.chmod(0o755)
            evidence = tmp_path / "evidence.json"
            env = {**os.environ, "FAKE_STATE": str(tmp_path / "calls"), "CMUX_PROOF_LOG_TOOL": str(log_tool),
                   "CMUX_PROOF_OPEN_TOOL": str(open_tool), "FAKE_OPEN_ARGS": str(tmp_path / "open-args"), "FAKE_APP": str(app.resolve())}
            done = subprocess.run(
                [sys.executable, "-I", str(PROOF), "--app", str(app), "--tag", "ccp-test", "--prompt", CONTEXT,
                 "--agent", "claude", "--cloud-backend", "staging", "--expected-api-origin",
                 "https://cloud-api-staging.cmux.dev", "--evidence", str(evidence)],
                env=env, capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            # LaunchServices does not pass the caller's environment: the socket must be an --env of open.
            open_args = (tmp_path / "open-args").read_text().splitlines()
            self.assertIn("CMUX_NEXT_SOCKET_PATH=/tmp/cmux-debug-ccp-test.sock", open_args)
            # CMUX_SOCKET_PATH marks another cmux and makes the app strip CMUX_NEXT_SOCKET_PATH.
            self.assertNotIn("CMUX_SOCKET_PATH=/tmp/cmux-debug-ccp-test.sock", open_args)
            text = evidence.read_text()
            self.assertNotIn(CONTEXT, text)
            self.assertNotIn(CONTEXT, done.stdout)
            self.assertNotIn("Navigate to", text)
            self.assertNotIn("abcdef123456", text)
            self.assertNotIn("token=", text)
            steps = {step["step"]: step for step in json.loads(text)["steps"]}

            failed = steps["cloud start-chat"]
            self.assertEqual(failed["exit"], 1)
            self.assertEqual(failed["stderr"], "chat.start_failed: machine m-1 never answered; the chat ([prompt]) was not sent")
            self.assertIn("chat.start_failed: machine m-1 never answered", done.stdout)
            self.assertEqual(failed["machine_id"], "m-1")
            # A machine already gone counts as deleted; another run's machine is never touched.
            self.assertEqual(steps["cloud machines delete"]["exit"], 0)
            self.assertEqual(json.loads(text)["machine_cleanup"], "killed")


# A chat whose turn failed: Cloud v2 answers its turn view on stdout with exit 1 (ops.ts TurnView: state, error,
# thread_id), and stderr holds only the projection's stats line. Run 48337228119 (prod codex) kept that stats line as
# the cause, read no events (no thread) and blamed the model stub's route.
FAILED_TURN_BRIDGE = r'''#!/usr/bin/env python3
import json, os, sys
words = sys.argv[1:]
assert words[0] == "cloud", words
if words[1] == "start-chat":
    prompt = words[words.index("--prompt") + 1]
    sys.stderr.write("projection cmux-proof-folder-x fd_1: 1 listings (1 directories, 0 ready before asked), "
                     "1 reads (19 bytes, 1 questions for many), 0 refused\n")
    print(json.dumps({"thread_id": "t-1", "machine_id": "m-1", "state": "failed", "last_seq": 4,
                      "error": "codex exited before its first turn (" + prompt + ")"}))
    sys.exit(1)
if words[1] == "events":
    assert words[2] == "t-1", words
    print(json.dumps({"events": [{"t": "error", "code": "agent.exited", "message": "codex: no model provider"}]}))
    sys.exit(0)
if words[1] == "chats":
    print(json.dumps({"chats": [{"thread_id": "t-1", "machine_id": "m-1", "title": "ccp-test"}]}))
    sys.exit(0)
if words[1:3] == ["machines", "list"]:
    print(json.dumps({"machines": []}))
    sys.exit(0)
if words[1:3] == ["machines", "delete"]:
    print(json.dumps({"ok": True}))
    sys.exit(0)
sys.exit(2)
'''


class CloudChatProofFailedTurnTests(unittest.TestCase):
    def test_failed_turn_keeps_the_chats_error_and_thread(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            app = tmp_path / "cmux NEXT DEV.app"
            cli = app / "Contents/Resources/bin/cmux"
            cli.parent.mkdir(parents=True)
            cli.write_text(FAKE_CMUX)
            cli.chmod(0o755)
            bridge = cli.parent / "cmux-cloud-v2-bridge"
            bridge.write_text(FAILED_TURN_BRIDGE)
            bridge.chmod(0o755)
            for name, body in (("log", FAKE_LOG), ("open", FAKE_OPEN)):
                (tmp_path / name).write_text(body)
                (tmp_path / name).chmod(0o755)
            evidence = tmp_path / "evidence.json"
            env = {**os.environ, "FAKE_STATE": str(tmp_path / "calls"), "CMUX_PROOF_LOG_TOOL": str(tmp_path / "log"),
                   "CMUX_PROOF_OPEN_TOOL": str(tmp_path / "open"), "FAKE_OPEN_ARGS": str(tmp_path / "open-args"),
                   "FAKE_APP": str(app.resolve())}
            done = subprocess.run(
                [sys.executable, "-I", str(PROOF), "--app", str(app), "--tag", "ccp-test", "--prompt", CONTEXT,
                 "--agent", "claude", "--cloud-backend", "staging", "--expected-api-origin",
                 "https://cloud-api-staging.cmux.dev", "--evidence", str(evidence)],
                env=env, capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            text = evidence.read_text()
            self.assertNotIn(CONTEXT, text)
            result = json.loads(text)
            steps = {step["step"]: step for step in result["steps"]}
            start = steps["cloud start-chat"]
            self.assertEqual(start["thread_id"], "t-1")
            self.assertTrue(start["stderr"].startswith("chat.failed: codex exited before its first turn"), start)
            self.assertIn("agent.exited: codex: no model provider", start["stderr"])
            self.assertNotIn("projection", start["stderr"])
            self.assertNotEqual(steps["cloud browser event proof"]["stderr"], "no chat in the start result")
            self.assertTrue(result["result"].startswith(
                "fail: cloud start-chat gave no reply: chat.failed: codex exited before its first turn"), result["result"])


FAKE_CLEANUP_CMUX = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
state = Path(os.environ["FAKE_STATE"])
words = sys.argv[1:]
verb = " ".join(words[:2])
assert "start-chat" not in words and "token" not in words, words
if verb == "cloud list-machines":
    print(json.dumps({"loaded": True, "account": {"signed_in": True}, "machines": [
        {"machine_id": "vm_abc123", "title": "ccp-1", "status": "running", "created_by": "a@b.c",
         "created_at": "2026-11-04T14:40:00Z"}]}))
elif verb == "cloud machine-status":
    assert words[words.index("--target") + 1] == "machine:vm_abc123", words
    print(json.dumps({"result": {"machine_id": "vm_abc123", "state": "running", "status": "running",
        "address": "10.0.0.9", "running_since": "2026-11-04T14:40:00Z", "note": "token=abcdef123456",
        "idle_pause": {"minutes": 30, "last_api_activity_at": 1793800000,
                       "last_decision": {"at": 1, "outcome": "kept", "reason": "token=abcdef123456", "run": {}}}}}))
elif verb == "cloud kill-machine":
    # --confirm last: before --json it took --json as its value and the CLI answered in human text.
    assert words == ["cloud", "kill-machine", "--target", "machine:vm_abc123", "--json", "--confirm"], words
    calls = int(state.read_text()) if state.exists() else 0
    state.write_text(str(calls + 1))
    if os.environ.get("FAKE_KILL") == "human":
        print("progress: asking the app " + "y" * 3000)
        sys.stderr.write("Couldn't delete machine vm_abc123: paused machines can't be deleted\n"
                         "token=abcdef123456\n" + "x" * 3000 + "\n")
        sys.exit(1)
    if calls == 0:
        sys.stderr.write(json.dumps({"code": "cloud.kill_failed", "message": "busy"}) + "\n")
        sys.exit(1)
    print(json.dumps({"ok": True}))
else:
    sys.exit(2)
'''


class CloudChatProofCleanupTests(unittest.TestCase):
    def run_proof(self, tmp_path: Path, *extra: str, kill: str = "") -> subprocess.CompletedProcess:
        app = tmp_path / "cmux NEXT DEV.app"
        cli = app / "Contents/Resources/bin/cmux"
        cli.parent.mkdir(parents=True, exist_ok=True)
        cli.write_text(FAKE_CLEANUP_CMUX)
        cli.chmod(0o755)
        env = {**os.environ, "FAKE_STATE": str(tmp_path / "calls"), "FAKE_KILL": kill}
        return subprocess.run(
            [sys.executable, "-I", str(PROOF), "--app", str(app), "--tag", "ccp-test",
             "--evidence", str(tmp_path / "evidence.json"), *extra],
            env=env, capture_output=True, text=True, timeout=120,
        )

    def test_cleanup_reads_status_and_retries_kill(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            done = self.run_proof(tmp_path, "--cleanup-machine", "vm_abc123")
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            text = (tmp_path / "evidence.json").read_text()
            self.assertNotIn("token=", text)
            for leaked in ("abcdef123456", "10.0.0.9", "a@b.c"):
                self.assertNotIn(leaked, text)
                self.assertNotIn(leaked, done.stdout)
            evidence = json.loads(text)
            self.assertEqual(evidence["result"], "pass")
            steps = {step["step"]: step for step in evidence["steps"]}
            self.assertTrue(steps["cloud list-machines (cleanup target)"]["listed"])
            status = steps["cloud machine-status"]["machine_status"]
            self.assertEqual(status["state"], "running")
            self.assertEqual(status["idle_pause"]["last_api_activity_at"], 1793800000)
            self.assertEqual(status["idle_pause"]["last_decision"]["outcome"], "kept")
            self.assertEqual(steps["cloud kill-machine"]["stderr"], "cloud.kill_failed: busy")
            self.assertEqual(steps["cloud kill-machine retry"]["exit"], 0)
            self.assertIn("cloud machine-status after kill", steps)

    def test_failed_kill_keeps_its_raw_output_without_secrets(self) -> None:
        # Run 41867887577: the kill exited 1 twice with no JSON error, and the evidence kept nothing.
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            done = self.run_proof(tmp_path, "--cleanup-machine", "vm_abc123", kill="human")
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            text = (tmp_path / "evidence.json").read_text()
            self.assertNotIn("token=", text)
            self.assertNotIn("abcdef123456", text)
            self.assertNotIn("paused machines", done.stdout)
            evidence = json.loads(text)
            self.assertEqual(evidence["result"], "fail: kill-machine failed twice")
            steps = {step["step"]: step for step in evidence["steps"]}
            for name in ("cloud kill-machine", "cloud kill-machine retry"):
                step = steps[name]
                self.assertEqual(step["stderr"], "kill-machine returned no JSON error")
                raw = step["raw"]
                self.assertEqual(raw["exit"], 1)
                self.assertTrue(raw["stdout"]["text"].startswith("progress: asking the app y"))
                self.assertTrue(raw["stdout"]["truncated"])  # one long line is still marked cut
                self.assertEqual(len(raw["stdout"]["text"]), 2048)
                self.assertTrue(raw["stderr"]["text"].startswith(
                    "Couldn't delete machine vm_abc123: paused machines can't be deleted\n"))
                self.assertEqual(raw["stderr"]["left_out"], 1)
                self.assertTrue(raw["stderr"]["truncated"])
                self.assertLessEqual(len(raw["stderr"]["text"]), 2048)

    def test_cleanup_refuses_a_malformed_machine_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            done = self.run_proof(Path(tmp), "--cleanup-machine", "vm_x; rm -rf /")
            self.assertEqual(done.returncode, 2)
            self.assertFalse((Path(tmp) / "calls").exists())


FAKE_HUNG_CMUX = r"""#!/usr/bin/env python3
import sys, time
if sys.argv[1:] == ["app", "identify", "--json"]:
    time.sleep(30)  # the app runs and holds its socket, but never answers (run 46320900345)
sys.exit(2)
"""

# `open -W` starts the app and waits on it: here a stand-in process under the bundle's MacOS folder.
FAKE_RUNNING_OPEN = r"""#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    --stderr|--stdout) : > "$2"; shift ;;
    --env) shift ;;
    --args) break ;;
    -*) ;;
    *) app="$1" ;;
  esac
  shift
done
exec "$app/Contents/MacOS/cmux DEV ccp-test"
"""

FAKE_SAMPLE = r"""#!/bin/sh
out=""
while [ $# -gt 0 ]; do [ "$1" = "-file" ] && out="$2"; shift; done
cat > "$out" <<'GRAPH'
Analysis of sampling cmux DEV ccp-test (pid 1) every 1 millisecond

Call graph:
    2000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 2000 start  (in dyld) + 6076  [0x1]
    +   2000 main  (in cmux DEV ccp-test) + 40  [0x2]
    +     2000 waitForDaemonHandshake  (in cmux DEV ccp-test) + 12  [0x3]
    2000 Thread_2
    + 2000 thread_start  (in libsystem_pthread.dylib) + 8  [0x4]

Total number in stack
GRAPH
"""

FAKE_PID_LOG = r"""#!/usr/bin/env python3
import sys
predicate = sys.argv[sys.argv.index("--predicate") + 1]
assert "processID IN {" in predicate, predicate
print("2026-11-29 15:17:20.1 E  cmux DEV ccp-test[9:1] [com.cmuxterm.app.next:launch] waiting on the daemon")
"""


class CloudChatProofHungAppTests(unittest.TestCase):
    sample_body = FAKE_SAMPLE

    def run_hung_app(self) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            app = tmp_path / "cmux DEV ccp-test.app"
            cli = app / "Contents/Resources/bin/cmux"
            cli.parent.mkdir(parents=True)
            cli.write_text(FAKE_HUNG_CMUX)
            cli.chmod(0o755)
            binary = app / "Contents/MacOS/cmux DEV ccp-test"
            binary.parent.mkdir(parents=True)
            binary.write_text("#!/usr/bin/env python3\nimport time\ntime.sleep(300)\n")  # pgrep -f sees its path
            binary.chmod(0o755)
            (app / "Contents/Info.plist").write_bytes(
                b'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                b'<key>CFBundleExecutable</key><string>cmux DEV ccp-test</string></dict></plist>')
            home = tmp_path / "home"
            (home / "Library/Logs/DiagnosticReports").mkdir(parents=True)
            tools = {}
            for name, body in (("open", FAKE_RUNNING_OPEN), ("log", FAKE_PID_LOG), ("sample", self.sample_body)):
                tools[name] = tmp_path / name
                tools[name].write_text(body)
                tools[name].chmod(0o755)
            evidence = tmp_path / "evidence.json"
            env = {**os.environ, "HOME": str(home), "CMUX_PROOF_LOG_TOOL": str(tools["log"]),
                   "CMUX_PROOF_OPEN_TOOL": str(tools["open"]), "CMUX_PROOF_SAMPLE_TOOL": str(tools["sample"]),
                   "CMUX_PROOF_READY_TIMEOUT": "3",
                   "CMUX_PROOF_LAUNCH_STALL_WINDOW": "1"}
            # Its own process group, so the fake app it launches (which can outlive it) is stopped by that group's id.
            proof = subprocess.Popen(
                [sys.executable, "-I", str(PROOF), "--app", str(app), "--tag", "ccp-test", "--prompt", CONTEXT,
                 "--agent", "claude", "--cloud-backend", "staging", "--expected-api-origin",
                 "https://cloud-api-staging.cmux.dev", "--evidence", str(evidence)],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
            )
            try:
                proof.communicate(timeout=240)
            finally:
                try:
                    os.killpg(proof.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass  # the group is gone, or only zombies are left in it (macOS answers EPERM)
                proof.wait()
            return {step["step"]: step for step in json.loads(evidence.read_text())["steps"]}

    def test_running_app_that_never_answers_says_where_it_waits(self) -> None:
        steps = self.run_hung_app()
        self.assertNotIn("relaunch after launch stall", steps)
        state = steps["launched app ready"]
        self.assertTrue(state["app_pids"], state)
        self.assertRegex(state["stderr"], r"^no answer in 3s: \d+ of \d+ probes timed out \(the last: timed out after \d+s\)$")
        self.assertIn("waiting on the daemon", state["app_log"]["lines"][0])
        graph = state["main_thread_sample"]["lines"]
        self.assertIn("waitForDaemonHandshake", graph[-1])
        self.assertFalse(any("Thread_2" in line or "thread_start" in line for line in graph), graph)


STALLED_SAMPLE = FAKE_SAMPLE.replace("waitForDaemonHandshake", "-[NSApplication init]")


class CloudChatProofStalledLaunchTests(CloudChatProofHungAppTests):
    """Run 48815776180: the app sat in NSApplication init on a CoreServices file-cache lock and never bound its socket."""
    sample_body = STALLED_SAMPLE

    def test_running_app_that_never_answers_says_where_it_waits(self) -> None:
        steps = self.run_hung_app()
        relaunch = steps["relaunch after launch stall"]
        self.assertEqual(relaunch["exit"], 0)
        self.assertIn("NSApplication init", relaunch["main_thread_sample"]["lines"][-1])
        self.assertEqual(steps["stop the stalled launch"]["exit"], 0)
        self.assertNotEqual(steps["launched app ready"]["exit"], 0)  # this fake app never answers, even relaunched


if __name__ == "__main__":
    unittest.main()


FAKE_UNREACHABLE_CMUX = r'''#!/usr/bin/env python3
import json, sys
if sys.argv[1:] == ["app", "identify", "--json"]:
    sys.stderr.write(json.dumps({"code": "app.unreachable", "details": {}, "message": "no cmux app is running"}) + "\n")
    sys.exit(3)
sys.exit(2)
'''

# `open -W` hands the app's stderr to the file it names, and returns when the app exits: here, at once.
FAKE_EXITING_OPEN = r'''#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    --stderr) printf 'Fatal error: launch refused caller-context-7f3a\ntoken=abcdef123456\n' > "$2"; shift ;;
    --stdout) : > "$2"; shift ;;
  esac
  shift
done
reports="$HOME/Library/Logs/DiagnosticReports"
printf '{"app_name":"cmux DEV ccp-test","bug_type":"309"}\n{"exception" : {"type":"EXC_BREAKPOINT","signal":"SIGTRAP"}}\n' \
  > "$reports/cmux DEV ccp-test-2026-11-28-143040.ips"
printf 'not ours\n' > "$reports/Other-2026-11-28-143040.ips"
exit 0
'''

FAKE_PROCESS_LOG = r'''#!/usr/bin/env python3
import sys
assert sys.argv[1] == "show", sys.argv
assert sys.argv[sys.argv.index("--predicate") + 1] == 'subsystem BEGINSWITH "com.cmuxterm.app."', sys.argv  # APP_LOG_PREDICATE since #66146
print("2026-11-28 14:30:40.1 E  cmux DEV ccp-test[9:1] [com.cmuxterm.app.next:launch] single instance: handing off")
'''


class CloudChatProofLaunchFailureTests(unittest.TestCase):
    def test_unready_app_says_why(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            app = tmp_path / "cmux DEV ccp-test.app"
            cli = app / "Contents/Resources/bin/cmux"
            cli.parent.mkdir(parents=True)
            cli.write_text(FAKE_UNREACHABLE_CMUX)
            cli.chmod(0o755)
            (app / "Contents/Info.plist").write_bytes(
                b'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                b'<key>CFBundleExecutable</key><string>cmux DEV ccp-test</string></dict></plist>')
            home = tmp_path / "home"
            reports = home / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            (reports / "cmux DEV ccp-test-2026-11-27-101010.ips").write_text("an older run's crash\n")
            os.utime(reports / "cmux DEV ccp-test-2026-11-27-101010.ips", (1, 1))
            tools = {}
            for name, body in (("open", FAKE_EXITING_OPEN), ("log", FAKE_PROCESS_LOG)):
                tools[name] = tmp_path / name
                tools[name].write_text(body)
                tools[name].chmod(0o755)
            evidence = tmp_path / "evidence.json"
            env = {**os.environ, "HOME": str(home), "CMUX_PROOF_LOG_TOOL": str(tools["log"]),
                   "CMUX_PROOF_OPEN_TOOL": str(tools["open"]), "CMUX_PROOF_READY_TIMEOUT": "1",
                   "CMUX_PROOF_LAUNCH_STALL_WINDOW": "1"}
            done = subprocess.run(
                [sys.executable, "-I", str(PROOF), "--app", str(app), "--tag", "ccp-test", "--prompt", CONTEXT,
                 "--agent", "claude", "--cloud-backend", "staging", "--expected-api-origin",
                 "https://cloud-api-staging.cmux.dev", "--evidence", str(evidence)],
                env=env, capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            text = evidence.read_text()
            self.assertNotIn(CONTEXT, text)
            self.assertNotIn("abcdef123456", text)
            steps = {step["step"]: step for step in json.loads(text)["steps"]}
            state = steps["launched app ready"]
            self.assertEqual(state["launcher_exit"], 0)
            self.assertEqual(state["app_pids"], [])
            self.assertFalse(state["socket"]["path_exists"])
            self.assertEqual(state["app_stderr"]["lines"], ["Fatal error: launch refused [prompt]"])
            self.assertEqual(state["app_stderr"]["left_out"], 1)
            self.assertIn("single instance: handing off", state["app_log"]["lines"][0])
            self.assertEqual([report["file"] for report in state["crash_reports"]],
                             ["cmux DEV ccp-test-2026-11-28-143040.ips"])
            self.assertIn("EXC_BREAKPOINT", state["crash_reports"][0]["exception"])
            self.assertNotIn("app_stderr", done.stdout)
