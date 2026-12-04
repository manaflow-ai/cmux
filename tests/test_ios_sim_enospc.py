#!/usr/bin/env python3
"""A full disk in a cmux-next-ios-sim.sh step is the host's fault: no verdict, exit 75 (scripts/ci/ios_sim_enospc.py).

2026-12-04: on cmux10s-mac-mini a UI test's app install found no space and xcodebuild retried it for 3490 s, then the
step failed as the commit's. The watch stops such a step at the first full-disk line, and cleanup turns its exit into
75 with "No space left on device" in the summary, the build-fleet controller's no-verdict exit and disk_full class.
"""
from __future__ import annotations

import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_sim_enospc  # noqa: E402

TOOL = ROOT / "scripts" / "ci" / "ios_sim_enospc.py"
SIM = ROOT / "scripts" / "ci" / "cmux-next-ios-sim.sh"


class FullDiskLines(unittest.TestCase):
    def test_matches(self) -> None:
        for text in ("cp: write error: No space left on device",
                     "error: unable to write file: ENOSPC",
                     "Error Domain=NSPOSIXErrorDomain Code=28 \"No space\"",
                     "The operation couldn't be completed. (NSPOSIXErrorDomain, code=28)",
                     "App installation failed\nUnderlying error: Not enough storage to install the app",
                     "An error was encountered: App installation failed: there is not enough space"):
            self.assertIsNotNone(ios_sim_enospc.find(text), text)

    def test_ignores(self) -> None:
        for text in ("workspace namespace", "App installation failed: the bundle has no Info.plist",
                     "Test Suite passed", "ENOSPCX"):
            self.assertIsNone(ios_sim_enospc.find(text), text)

    def test_scan_dir_stdin_and_free_space(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "logs").mkdir()
            (Path(d) / "logs" / "ui.log").write_text("ok\nerror: No space left on device\n")
            (Path(d) / "x.xcresult").mkdir()
            (Path(d) / "x.xcresult" / "a.log").write_text("ENOSPC\n")
            r = subprocess.run([sys.executable, "-I", str(TOOL), "scan", d], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0)
            self.assertIn("No space left on device", r.stdout)
            r = subprocess.run([sys.executable, "-I", str(TOOL), "scan", "-"], input="App installation failed\n"
                               "reason: insufficient storage\n", capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(ios_sim_enospc.main(["scan", d]), 1)
            full = os.statvfs_result((4096, 4096, 100, 10, 10, 0, 0, 0, 0, 255))
            with mock.patch.object(ios_sim_enospc.os, "statvfs", lambda p: full):
                self.assertIn("MiB free", ios_sim_enospc.full_volume(d))


class Watch(unittest.TestCase):
    def test_watch_stops_the_step_at_a_full_disk_line(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            # A step that retries for ever: a child that sleeps, and a TERM trap like the script's.
            step = subprocess.Popen(["bash", "-c", "trap 'exit 143' TERM; sleep 300 & echo $! >\"$0/kid\"; "
                                     "while :; do sleep 0.1; done", d])
            self.addCleanup(lambda: step.poll() is None and step.kill())
            for _ in range(50):
                if (Path(d) / "kid").exists() and (Path(d) / "kid").read_text().strip():
                    break
                time.sleep(0.1)
            kid = int((Path(d) / "kid").read_text())
            watch = subprocess.Popen([sys.executable, "-I", str(TOOL), "watch", "--dir", d, "--pid", str(step.pid),
                                      "--interval", "0.2", "--grace", "2"], stderr=subprocess.PIPE, text=True)
            time.sleep(0.5)
            self.assertIsNone(step.poll(), "no full-disk line yet: the step runs on")
            (Path(d) / "xcodebuild.log").write_text("Installing...\nApp installation failed\nNot enough storage\n")
            _, err = watch.communicate(timeout=30)
            self.assertEqual(watch.returncode, 28, err)
            self.assertIn("No space left on device", err)
            self.assertEqual(step.wait(timeout=10), 143)
            for _ in range(50):
                try:
                    os.kill(kid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.1)
            else:
                os.kill(kid, signal.SIGKILL)
                self.fail("the step's child kept running")

    def test_watch_ends_with_its_step(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            step = subprocess.Popen(["sleep", "0.5"])
            threading.Thread(target=step.wait, daemon=True).start()  # reaped, as the step's parent does
            r = subprocess.run([sys.executable, "-I", str(TOOL), "watch", "--dir", d, "--pid", str(step.pid),
                                "--interval", "0.2"], capture_output=True, text=True, timeout=30)
            self.assertEqual(r.returncode, 0, r.stderr)


class Wiring(unittest.TestCase):
    """cleanup's full-disk block, run as the script runs it: a failed step whose logs say ENOSPC exits 75."""

    def block(self) -> str:
        src = SIM.read_text()
        m = re.search(r"\n(  if \[\[ \"\$result\" -ne 0 && -n \"\$\{work:-\}\".*?\n  fi\n)", src, re.S)
        self.assertIsNotNone(m, "cleanup's full-disk block")
        self.assertIn('[[ -z "$enospc_line" ]] || exit 75', src)
        self.assertIn('ios_sim_enospc.py watch --dir "$work" --pid $$ &', src)
        self.assertIn('simctl_install_err="$(xcrun simctl --set "$sims" "$@" 2>&1 >/dev/null)"', src)
        return m.group(1)

    def run_cleanup(self, result: int, log: str, install_err: str = "") -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as d:
            work = Path(d) / "work"
            work.mkdir()
            (work / "step.log").write_text(log)
            script = ("note() { printf '%s\\n' \"$*\" >>\"$work/summary\"; }\n"
                      f"cleanup() {{\n  local result={result} enospc_line=\"\"\n{self.block()}"
                      "  [[ -z \"$enospc_line\" ]] || exit 75\n  return \"$result\"\n}\n"
                      "trap cleanup EXIT\nexit $0\n")
            r = subprocess.run(["bash", "-c", script, str(result)], cwd=ROOT, capture_output=True, text=True,
                               env=dict(os.environ, work=str(work), simctl_install_err=install_err))
            summary = (work / "summary").read_text() if (work / "summary").exists() else ""
            return r.returncode, summary

    def test_a_failed_step_on_a_full_disk_is_no_verdict(self) -> None:
        rc, summary = self.run_cleanup(1, "xcodebuild: error: No space left on device\n")
        self.assertEqual(rc, 75)
        self.assertIn("host fault: the disk is full (No space left on device)", summary)
        rc, _ = self.run_cleanup(143, "", "App installation failed\nNot enough storage on the device")
        self.assertEqual(rc, 75)

    def test_other_ends_keep_their_exit(self) -> None:
        self.assertEqual(self.run_cleanup(1, "Test Case failed\n"), (1, ""))
        self.assertEqual(self.run_cleanup(0, "No space left on device\n"), (0, ""))


if __name__ == "__main__":
    unittest.main()
