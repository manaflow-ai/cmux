#!/usr/bin/env python3
"""A full disk in a cmux-next-ios-sim.sh step is the host's fault: no verdict, exit 75 (scripts/ci/ios_sim_enospc.py).

2026-12-04: on a fleet mini a UI test's app install found no space and xcodebuild retried it for 3490 s, then the
step failed as the commit's. The watch stops such a step at a full disk, and cleanup turns its exit into 75 with "No
space left on device" in the summary, the build-fleet controller's no-verdict exit and disk_full class.

Review of cmux#74521: a watch stop on low free space exited 143 (cleanup freed the space, then scanned); the watch said
so before it stopped anything; a bare ENOSPC or "App installation failed ... Storage" in any log matched. Each has a
test here that fails without its fix.
"""
from __future__ import annotations

import importlib.util
import os
import re
import select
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

# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", Path(__file__).resolve().parent / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)

TOOL = ROOT / "scripts" / "ci" / "ios_sim_enospc.py"
SIM = ROOT / "scripts" / "ci" / "cmux-next-ios-sim.sh"
# That mini's install failure, as xcodebuild logged it (2026-12-04, ios-live slot 3, ui-test.log).
CMUX10S = ("IDELaunchReport: Launching CmuxMobileApp Finished with error: App installation failed: Unable to Install "
           "“cmux”\nFailure Reason: This app can’t be installed because there isn’t enough storage. "
           "Delete one or more apps, or manage your storage in Settings.\nDomain: MIInstallerErrorDomain\n")


def statvfs_with(free: int):
    """os.statvfs that says FREE bytes are free on every volume."""
    blocks = free // 4096
    return lambda p: os.statvfs_result((4096, 4096, 1 << 30, blocks, blocks, 0, 0, 0, 0, 255))


# A sitecustomize that fakes statvfs for the watch and scan subprocesses: FAKE_FREE_FILE holds the free bytes.
SITE = """import os
_real = os.statvfs
def _fake(p):
    f = os.environ.get("FAKE_FREE_FILE")
    try:
        free = int(open(f).read())
    except Exception:
        return _real(p)
    b = free // 4096
    return os.statvfs_result((4096, 4096, 1 << 30, b, b, 0, 0, 0, 0, 255))
os.statvfs = _fake
"""


class FullDiskLines(unittest.TestCase):
    def test_matches_the_tools_full_disk_lines(self) -> None:
        for text in ("cp: write error: No space left on device",
                     "error: failed to write: No space left on device (os error 28)",
                     "OSError: [Errno 28] No space left on device: '/x'",
                     "Error: ENOSPC: no space left on device, write",
                     "Error Domain=NSPOSIXErrorDomain Code=28 \"No space\"",
                     "The operation couldn't be completed. (NSPOSIXErrorDomain, code=28)",
                     CMUX10S,
                     "This app can't be installed because there isn't enough storage."):
            self.assertIsNotNone(ios_sim_enospc.find(text), text)

    def test_ignores_what_only_looks_like_one(self) -> None:
        # The review's cases: a bare errno name (a source line a compiler quotes) and an install failure for another
        # reason with "Storage" somewhere after it.
        for text in ("workspace namespace", "ENOSPC", "    libc::ENOSPC => \"disk full\",", "ENOSPCX",
                     "App installation failed: the bundle has no Info.plist\nStorage: 3 items",
                     "App installation failed\nUnderlying error: Not enough space in the queue",
                     "Test Suite passed", "no space left on device"):
            self.assertIsNone(ios_sim_enospc.find(text), text)

    def test_only_the_runs_own_logs(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            for sub in ("x.xcresult", "sims", "pair-rig", "nested"):
                (Path(d) / sub).mkdir()
                (Path(d) / sub / "a.log").write_text("No space left on device\n")
            (Path(d) / "notes.txt").write_text("No space left on device\n")
            self.assertEqual(list(ios_sim_enospc.logs(d)), [])
            (Path(d) / "ui-test.log").write_text(CMUX10S)
            self.assertEqual([Path(p).name for p in ios_sim_enospc.logs(d)], ["ui-test.log"])


class Scan(unittest.TestCase):
    def scan(self, *args: str, free: int, stdin: str = "") -> tuple[int, str]:
        out: list[str] = []
        with mock.patch.object(ios_sim_enospc.os, "statvfs", statvfs_with(free)), \
                mock.patch.object(sys, "stdin", mock.Mock(read=lambda: stdin)), \
                mock.patch("builtins.print", lambda *a, **k: out.append(" ".join(map(str, a)))):
            rc = ios_sim_enospc.main(["scan", *args])
        return rc, "\n".join(out)

    def test_a_line_counts_only_with_a_nearly_full_volume(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "build.log").write_text("ok\nld: write failed: No space left on device\n")
            # A host with room: a quoted source line or a test's output, not a full disk.
            self.assertEqual(self.scan(d, free=50 << 30)[0], 1)
            rc, line = self.scan(d, free=200 << 20)
            self.assertEqual(rc, 0)
            self.assertIn("No space left on device", line)
            # The watch saw it nearly full earlier (its 27), though cleanup has freed space since.
            rc, line = self.scan("--low", d, free=50 << 30)
            self.assertEqual((rc, "No space left on device" in line), (0, True))

    def test_stdin_and_a_full_volume(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            rc, line = self.scan("--low", "-", d, free=50 << 30, stdin=CMUX10S)
            self.assertEqual(rc, 0)
            self.assertIn("enough storage", line)
            # Under 64 MiB is a full disk with no line at all.
            rc, line = self.scan(d, free=10 << 20)
            self.assertEqual(rc, 0)
            self.assertIn("MiB free on the volume", line)
            self.assertEqual(self.scan(d, free=50 << 30)[0], 1)


class Watch(unittest.TestCase):
    """The real watch, on a step that loops for ever (a child that sleeps, and the script's TERM trap)."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)]))
        (self.tmp / "site").mkdir()
        (self.tmp / "site" / "sitecustomize.py").write_text(SITE)
        self.free = self.tmp / "free"
        self.free.write_text(str(50 << 30))
        self.work = self.tmp / "work"
        self.work.mkdir()

    def start(self) -> tuple[subprocess.Popen, int, subprocess.Popen]:
        (self.tmp / "kid").unlink(missing_ok=True)
        step = subprocess.Popen(["bash", "-c", "trap 'echo cleanup; read -r release; exit 143' TERM; "
                                 "sleep 300 & echo $! >\"$0/kid\"; "
                                 "while :; do sleep 0.1; done", str(self.tmp)],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.addCleanup(step.stdin.close)
        self.addCleanup(step.stdout.close)
        self.addCleanup(step.wait, timeout=5)
        self.addCleanup(lambda: step.poll() is None and step.kill())
        for _ in range(50):
            kid = self.tmp / "kid"
            if kid.exists() and kid.read_text().strip():
                break
            time.sleep(0.1)
        pid = int((self.tmp / "kid").read_text())
        self.addCleanup(self.kill_quietly, pid)
        env = dict(os.environ, PYTHONPATH=str(self.tmp / "site"), FAKE_FREE_FILE=str(self.free))
        # Not -I: the sitecustomize that fakes statvfs is on PYTHONPATH.
        watch = subprocess.Popen([sys.executable, str(TOOL), "watch", "--dir", str(self.work), "--pid", str(step.pid),
                                  "--interval", "0.2", "--grace", "2"], stderr=subprocess.PIPE, text=True, env=env, stdin=subprocess.DEVNULL)
        self.addCleanup(lambda: watch.poll() is None and watch.kill())
        return step, int((self.tmp / "kid").read_text()), watch

    @staticmethod
    def kill_quietly(pid: int) -> None:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def assert_gone(self, pid: int) -> None:
        if not process_gone.died(pid, within=5):
            self.kill_quietly(pid)
            self.fail("the step's child kept running")

    def ask(self, watch: subprocess.Popen) -> tuple[int, str]:
        """The cleanup's ask: SIGTERM, then the exit status."""
        self.assertIsNone(watch.poll(), "the watch exited before cleanup asked")
        watch.send_signal(signal.SIGTERM)
        _, err = watch.communicate(timeout=30)
        return watch.returncode, err

    def wait_for_cleanup(self, step: subprocess.Popen, kid: int) -> None:
        # The real step is still alive during its trap. Keep the fixture alive until the watch replies too.
        readable, _, _ = select.select([step.stdout], [], [], 20)
        self.assertTrue(readable, "the step did not enter its TERM trap")
        self.assertEqual(step.stdout.readline(), "cleanup\n")
        self.assert_gone(kid)

    def test_a_line_on_a_nearly_full_volume_stops_the_step_and_the_verdict_waits_for_cleanup(self) -> None:
        step, kid, watch = self.start()
        (self.work / "ui-test.log").write_text(CMUX10S)
        time.sleep(1)
        self.assertIsNone(step.poll(), "a full-disk line on a volume with room: the step runs on")
        self.free.write_text(str(300 << 20))
        self.wait_for_cleanup(step, kid)
        rc, err = self.ask(watch)
        step.stdin.close()
        self.assertEqual(step.wait(timeout=20), 143)
        self.assertEqual(rc, ios_sim_enospc.FULL, err)
        self.assertIn("stopped the step. No space left on device", err)

    def test_a_full_volume_with_no_line_is_full_after_cleanup_frees_it(self) -> None:
        # The MUST of the review: the watch stopped the step on free space alone, cleanup removed the simulator set
        # (the space came back), and the verdict was lost. The watch keeps it for the cleanup's ask.
        step, kid, watch = self.start()
        self.free.write_text(str(10 << 20))
        self.wait_for_cleanup(step, kid)
        self.free.write_text(str(50 << 30))  # cleanup freed the space
        rc, err = self.ask(watch)
        step.stdin.close()
        self.assertEqual(step.wait(timeout=20), 143)
        self.assertEqual(rc, ios_sim_enospc.FULL, err)
        self.assertIn("MiB free on the volume", err)

    def test_an_ask_with_no_full_disk_says_whether_a_volume_was_low(self) -> None:
        step, _, watch = self.start()
        time.sleep(0.6)
        rc, _ = self.ask(watch)
        self.assertEqual(rc, 0)
        step.kill()
        step, _, watch = self.start()
        self.free.write_text(str(500 << 20))  # nearly full, never under 64 MiB, no line: not stopped
        time.sleep(1)
        self.assertIsNone(step.poll())
        self.free.write_text(str(50 << 30))
        rc, _ = self.ask(watch)
        self.assertEqual(rc, ios_sim_enospc.LOW)
        step.kill()

    def test_the_watch_says_it_after_the_stop(self) -> None:
        # Its line can go to a log on the full disk: a failed write must not keep it from stopping the step.
        src = TOOL.read_text()
        body = src[src.index("def watch("):src.index("def main(")]
        self.assertLess(body.index("stop(a.pid, a.grace)"), body.index("say(f\"ios_sim_enospc: the disk is full"))
        with mock.patch("builtins.print", side_effect=OSError(28, "No space left on device")):
            ios_sim_enospc.say("x")  # dropped, no raise

    def test_watch_ends_with_its_step(self) -> None:
        step = subprocess.Popen(["sleep", "0.5"])
        threading.Thread(target=step.wait, daemon=True).start()  # reaped, as the step's parent does
        r = subprocess.run([sys.executable, "-I", str(TOOL), "watch", "--dir", str(self.work), "--pid", str(step.pid),
                            "--interval", "0.2"], capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)


class Wiring(unittest.TestCase):
    """cleanup's watch ask and full-disk block, run as the script runs them."""

    def blocks(self) -> tuple[str, str]:
        src = SIM.read_text()
        ask = re.search(r"\n(  if \[\[ -n \"\$\{enospc_watch:-\}\" \]\]; then\n.*?\n  fi\n  local enospc_low=.*?\n)", src,
                        re.S)
        verdict = re.search(r"\n(  if \[\[ \"\$result\" -ne 0 && \"\$enospc_said\" == 28 \]\]; then\n.*?\n  fi\n"
                            r"  if \[\[ -n \"\$enospc_line\" \]\]; then\n.*?\n  fi\n)", src, re.S)
        self.assertIsNotNone(ask, "cleanup's ask of the watch")
        self.assertIsNotNone(verdict, "cleanup's full-disk block")
        self.assertIn('[[ -z "$enospc_line" ]] || exit 75', src)
        self.assertIn('ios_sim_enospc.py watch --dir "$work" --volume "${HOME:-/}" --pid $$ &', src)
        self.assertIn('simctl_install_err="$(xcrun simctl --set "$sims" "$@" 2>&1 >/dev/null)"', src)
        # The ask comes before anything cleanup frees (the simulator set).
        self.assertLess(src.index(ask.group(1)), src.index('xcrun simctl --set "$sims" delete all'))
        return ask.group(1), verdict.group(1)

    def run_cleanup(self, result: int, log: str, *, install_err: str = "", watch_rc: int | None = None,
                    free: int = 50 << 30) -> tuple[int, str]:
        ask, verdict = self.blocks()
        with tempfile.TemporaryDirectory() as d:
            work = Path(d) / "work"
            work.mkdir()
            (work / "step.log").write_text(log)
            (Path(d) / "site").mkdir()
            (Path(d) / "site" / "sitecustomize.py").write_text(SITE)
            (Path(d) / "free").write_text(str(free))
            # A stand-in for the watch that answers the ask with WATCH_RC.
            watch = (f"(trap 'exit {watch_rc}' TERM; while :; do sleep 0.1; done) & enospc_watch=$!\nsleep 0.3\n"
                     if watch_rc is not None else "enospc_watch=\"\"\n")
            script = ("note() { printf '%s\\n' \"$*\" >>\"$work/summary\"; }\n" + watch +
                      f"cleanup() {{\n  local result={result} enospc_line=\"\" enospc_said=0\n{ask}{verdict}"
                      "  [[ -z \"$enospc_line\" ]] || exit 75\n  return \"$result\"\n}\n"
                      "trap cleanup EXIT\nexit $0\n")
            # python3 (not -I in this harness) picks up the statvfs fake through PYTHONPATH.
            script = script.replace("python3 -I ", "python3 ")
            r = subprocess.run(["bash", "-c", script, str(result)], cwd=ROOT, capture_output=True, text=True,
                               env=dict(os.environ, work=str(work), simctl_install_err=install_err,
                                        PYTHONPATH=str(Path(d) / "site"), FAKE_FREE_FILE=str(Path(d) / "free")),
                               timeout=60)
            summary = (work / "summary").read_text() if (work / "summary").exists() else ""
            return r.returncode, summary

    def test_the_watchs_stop_is_no_verdict_though_cleanup_freed_the_space(self) -> None:
        rc, summary = self.run_cleanup(143, "", watch_rc=28)
        self.assertEqual(rc, 75)
        self.assertIn("host fault: the disk is full (No space left on device): the full-disk watch stopped the step",
                      summary)

    def test_a_failed_step_on_a_full_disk_is_no_verdict(self) -> None:
        rc, summary = self.run_cleanup(1, "xcodebuild: error: No space left on device\n", watch_rc=27)
        self.assertEqual(rc, 75)
        self.assertIn("host fault: the disk is full (No space left on device): xcodebuild", summary)
        self.assertEqual(self.run_cleanup(65, "", install_err=CMUX10S, free=100 << 20)[0], 75)

    def test_other_ends_keep_their_exit(self) -> None:
        self.assertEqual(self.run_cleanup(1, "Test Case failed\n", watch_rc=0), (1, ""))
        # A full-disk line on a host that never ran low: a quoted source line or a test's output, the step's own red.
        self.assertEqual(self.run_cleanup(1, "warning: \"No space left on device (os error 28)\"\n", watch_rc=0), (1, ""))
        self.assertEqual(self.run_cleanup(0, "No space left on device\n", watch_rc=28), (0, ""))
        self.assertEqual(self.run_cleanup(1, "Test Case failed\n"), (1, ""))


if __name__ == "__main__":
    unittest.main()
