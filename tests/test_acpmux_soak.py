#!/usr/bin/env python3
"""scripts/ci/acpmux_soak.py against a stub acpmux: a hung call or a stall file fails, a daemon that never
starts could not run, an acpmux that answers passes (cmux#65717). A hang keeps its evidence: the daemon's
threads taken while the call still waits, the call's stderr, and daemon.log's tail in the log (NIGHTLY
4687915490001's soak said only which 8 sends hung)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOAK = ROOT / "scripts" / "ci" / "acpmux_soak.py"

# STUB_MODE: ok (every call answers), hang (a history read after a restart never answers, as
# NIGHTLY 4614691423701's acpmux did), sendhang (a send after a restart never answers, as NIGHTLY
# 4687915490001's soak saw), stall (answers, and its runtime stall recorder wrote a file), down (the
# daemon never starts). A started daemon is a sleeping process of its own session, its pid in
# daemon.pid, as acpmux writes it; a stop ends it.
STUB = r'''#!/usr/bin/env python3
import os, signal, subprocess, sys, time
mode = os.environ["STUB_MODE"]
home = os.environ["ACPMUX_HOME"]
args = sys.argv[1:]
pidfile = os.path.join(home, "daemon.pid")
assert not any(k.startswith("CMUX_") for k in os.environ), "the caller's cmux variables reach the daemon"
if args[:1] == ["--version"]:
    print("acpmux 0 (stub)"); sys.exit(0)
if args[:2] in (["daemon", "start"], ["daemon", "status"]):
    if mode == "down":
        sys.exit(1)
    if args[1] == "start" and not os.path.exists(pidfile):
        daemon = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"], start_new_session=True,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        open(pidfile, "w").write(str(daemon.pid))
        open(os.path.join(home, "daemon.log"), "a").write("\x1b[2mstub daemon log line\x1b[0m\n")
    sys.exit(0)
if args[:2] == ["daemon", "stop"]:
    if os.path.exists(pidfile):
        try:
            os.kill(int(open(pidfile).read()), signal.SIGKILL)
        except (OSError, ValueError):
            pass
        os.remove(pidfile)
    open(os.path.join(home, "restarted"), "w").close(); sys.exit(0)
hung = {"hang": "history", "sendhang": "send"}.get(mode)
if args[:1] == [hung] and os.path.exists(os.path.join(home, "restarted")):
    sys.stderr.write("stub: waiting on the daemon\n"); sys.stderr.flush()
    time.sleep(30)
if mode == "stall":
    os.makedirs(os.path.join(home, "stalls"), exist_ok=True)
    open(os.path.join(home, "stalls", "stall-1.txt"), "w").write("stacks")
sys.exit(0)
'''


class AcpmuxSoakTests(unittest.TestCase):
    def soak(self, mode: str) -> tuple[int, dict, Path]:
        tmp = Path(tempfile.mkdtemp())
        stub = tmp / "acpmux"
        stub.write_text(STUB)
        stub.chmod(0o755)
        env = dict(os.environ, STUB_MODE=mode, CMUX_SOCKET_PATH="/nowhere", ACPMUX_HOME="/nowhere")
        out = tmp / "out"
        done = subprocess.run([sys.executable, "-I", str(SOAK), "--acpmux", str(stub), "--out", str(out),
                               "--chats", "2", "--rounds", "1", "--load", "0", "--call-seconds", "2"],
                              env=env, capture_output=True, text=True, timeout=120)
        report = json.loads((out / "report.json").read_text())
        self.stderr = done.stderr
        return done.returncode, report, out

    def test_an_acpmux_that_answers_passes(self) -> None:
        status, report, _ = self.soak("ok")
        self.assertEqual(status, 0, report)
        self.assertEqual(report["verdict"], "pass")

    def test_a_call_that_never_answers_after_a_restart_fails(self) -> None:
        status, report, _ = self.soak("hang")
        self.assertEqual(status, 1, report)
        self.assertEqual(report["verdict"], "stall")
        self.assertTrue(any(h["call"].startswith("history ") for h in report["hangs"]), report)

    def test_a_hang_keeps_the_daemons_threads_the_calls_stderr_and_the_logs_tail(self) -> None:
        status, report, out = self.soak("sendhang")
        self.assertEqual(status, 1, report)
        self.assertTrue(report["hangs"] and all(h["call"].startswith("send ") for h in report["hangs"]), report)
        hang = report["hangs"][0]
        self.assertIn("stub: waiting on the daemon", hang["stderr"])
        self.assertEqual(len(hang["load"]), 3)
        capture = report["capture"]
        self.assertTrue(capture["call"].startswith("send "), capture)
        self.assertIsInstance(capture["pid"], int)
        if sys.platform.startswith("linux"):
            # /proc always reads a process of the same user: the threads are there.
            self.assertEqual(capture.get("file"), "hang-daemon-stacks.txt", capture)
            self.assertIn(f"pid {capture['pid']}:", (out / capture["file"]).read_text())
        else:
            # `sample` may not read every process; a capture that fails says why and holds nothing else.
            self.assertTrue(capture.get("file") or capture.get("error"), capture)
        if capture.get("file"):
            self.assertTrue((out / capture["file"]).is_file())
            self.assertIn("the daemon's threads", self.stderr)
        self.assertIn("daemon.log", self.stderr)
        self.assertIn("stub daemon log line", self.stderr)
        self.assertNotIn("\x1b[", self.stderr)
        self.assertTrue((out / "daemon.log").is_file())

    def test_a_soak_that_passes_takes_no_capture(self) -> None:
        status, report, _ = self.soak("ok")
        self.assertEqual(status, 0, report)
        self.assertIsNone(report["capture"])
        self.assertNotIn("daemon.log", self.stderr)

    def test_a_runtime_stall_file_fails_and_is_kept(self) -> None:
        status, report, out = self.soak("stall")
        self.assertEqual(status, 1, report)
        self.assertEqual(report["stall_files"], ["stall-1.txt"])
        self.assertTrue((out / "stall-1.txt").exists())

    def test_a_daemon_that_never_starts_could_not_run(self) -> None:
        status, report, _ = self.soak("down")
        self.assertEqual(status, 3, report)
        self.assertEqual(report["verdict"], "cannot-run")


if __name__ == "__main__":
    unittest.main()
