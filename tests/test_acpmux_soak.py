#!/usr/bin/env python3
"""scripts/ci/acpmux_soak.py against a stub acpmux: a hung call or a stall file fails, a daemon that never
starts could not run, an acpmux that answers passes (cmux#65717)."""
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
# NIGHTLY 4614691423701's acpmux did), stall (answers, and its runtime stall recorder wrote a file),
# down (the daemon never starts).
STUB = r'''#!/usr/bin/env python3
import os, sys, time
mode = os.environ["STUB_MODE"]
home = os.environ["ACPMUX_HOME"]
args = sys.argv[1:]
assert not any(k.startswith("CMUX_") for k in os.environ), "the caller's cmux variables reach the daemon"
if args[:1] == ["--version"]:
    print("acpmux 0 (stub)"); sys.exit(0)
if args[:2] in (["daemon", "start"], ["daemon", "status"]):
    sys.exit(1 if mode == "down" else 0)
if args[:2] == ["daemon", "stop"]:
    open(os.path.join(home, "restarted"), "w").close(); sys.exit(0)
if mode == "hang" and args[:1] == ["history"] and os.path.exists(os.path.join(home, "restarted")):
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
