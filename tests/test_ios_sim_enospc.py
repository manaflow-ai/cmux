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

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os
import re
import select
import shutil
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


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4

# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", Path(__file__).resolve().parent / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)

TOOL = ROOT / "scripts" / "ci" / "ios_sim_enospc.py"
SIM = ROOT / "scripts" / "ci" / "cmux-next-ios-sim.sh"
_ASK_RE = re.compile(r"\n(  if \[\[ -n \"\$\{enospc_watch:-\}\" \]\]; then\n.*?\n  fi\n  local enospc_low=.*?\n)", re.S)
_VERDICT_RE = re.compile(
    r"\n(  if \[\[ \"\$result\" -ne 0 && \"\$enospc_said\" == 28 \]\]; then\n.*?\n  fi\n"
    r"  if \[\[ -n \"\$enospc_line\" \]\]; then\n.*?\n  fi\n)",
    re.S,
)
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

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="enospc-watch-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        site_dir = base_dir / "site"
        site_dir.mkdir()
        (site_dir / "sitecustomize.py").write_text(SITE)
        base_env = dict(os.environ, PYTHONPATH=str(site_dir), PYTHONDONTWRITEBYTECODE="1")

        def run_case(name: str):
            case_dir = base_dir / name
            case_dir.mkdir()
            work = case_dir / "work"
            work.mkdir()
            free_path = case_dir / "free"
            free_path.write_text(str(50 << 30))

            if name == "ends_with_step":
                sleeper = subprocess.Popen(["sleep", "0.5"], stdin=subprocess.DEVNULL)
                threading.Thread(target=sleeper.wait, daemon=True).start()
                r = subprocess.run(
                    [sys.executable, "-I", str(TOOL), "watch", "--dir", str(work), "--pid", str(sleeper.pid),
                     "--interval", "0.2"],
                    capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL,
                )
                return name, (r.returncode, r.stderr)

            release_file = case_dir / "release"
            step = subprocess.Popen(
                ["bash", "-c", "trap 'echo cleanup; while [ ! -f \"$0/release\" ]; do sleep 0.05; done; exit 143' TERM; "
                 "sleep 300 & echo $! >\"$0/kid\"; "
                 "while :; do sleep 0.1; done", str(case_dir)],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
            )
            kid_pid: int | None = None
            watch: subprocess.Popen | None = None
            try:
                for _ in range(50):
                    kid = case_dir / "kid"
                    if kid.exists() and kid.read_text().strip():
                        break
                    time.sleep(0.1)
                kid_pid = int((case_dir / "kid").read_text())
                env = dict(base_env, FAKE_FREE_FILE=str(free_path))
                watch = subprocess.Popen(
                    [sys.executable, str(TOOL), "watch", "--dir", str(work), "--pid", str(step.pid),
                     "--interval", "0.2", "--grace", "2"],
                    stderr=subprocess.PIPE, text=True, env=env, stdin=subprocess.DEVNULL,
                )
                if name == "line_nearly_full":
                    (work / "ui-test.log").write_text(CMUX10S)
                    time.sleep(1)
                    still_running = step.poll() is None
                    free_path.write_text(str(300 << 20))
                    readable, _, _ = select.select([step.stdout], [], [], 20)
                    line = step.stdout.readline() if readable else ""
                    kid_gone = process_gone.died(kid_pid, within=5)
                    watch_alive = watch.poll() is None
                    watch.send_signal(signal.SIGTERM)
                    _, err = watch.communicate(timeout=30)
                    release_file.touch()
                    step_rc = step.wait(timeout=20)
                    result = (still_running, bool(readable), line, kid_gone, watch_alive, watch.returncode, err, step_rc)
                elif name == "full_no_line":
                    free_path.write_text(str(10 << 20))
                    readable, _, _ = select.select([step.stdout], [], [], 20)
                    line = step.stdout.readline() if readable else ""
                    kid_gone = process_gone.died(kid_pid, within=5)
                    free_path.write_text(str(50 << 30))
                    watch_alive = watch.poll() is None
                    watch.send_signal(signal.SIGTERM)
                    _, err = watch.communicate(timeout=30)
                    release_file.touch()
                    step_rc = step.wait(timeout=20)
                    result = (bool(readable), line, kid_gone, watch_alive, watch.returncode, err, step_rc)
                elif name == "ask_clean":
                    time.sleep(0.6)
                    watch_alive = watch.poll() is None
                    watch.send_signal(signal.SIGTERM)
                    _, err = watch.communicate(timeout=30)
                    step.kill()
                    result = (watch_alive, watch.returncode, err)
                elif name == "ask_low":
                    free_path.write_text(str(500 << 20))
                    time.sleep(1)
                    still_running = step.poll() is None
                    free_path.write_text(str(50 << 30))
                    watch_alive = watch.poll() is None
                    watch.send_signal(signal.SIGTERM)
                    _, err = watch.communicate(timeout=30)
                    step.kill()
                    result = (still_running, watch_alive, watch.returncode, err)
                else:
                    raise AssertionError(f"unknown watch case {name}")
                step.wait(timeout=20)
                return name, result
            finally:
                if watch is not None and watch.poll() is None:
                    watch.kill()
                    watch.wait(timeout=5)
                if step.poll() is None:
                    step.kill()
                try:
                    step.stdout.close()
                except Exception:
                    pass
                step.wait(timeout=5)
                if kid_pid is not None:
                    cls.kill_quietly(kid_pid)

        order = ("line_nearly_full", "ask_low", "full_no_line", "ask_clean", "ends_with_step")
        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._cases = dict(pool.map(run_case, order))

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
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
        still_running, readable, line, kid_gone, watch_alive, rc, err, step_rc = self._cases["line_nearly_full"]
        self.assertTrue(still_running, "a full-disk line on a volume with room: the step runs on")
        self.assertTrue(readable, "the step did not enter its TERM trap")
        self.assertEqual(line, "cleanup\n")
        self.assertTrue(kid_gone, "the step's child kept running")
        self.assertTrue(watch_alive, "the watch exited before cleanup asked")
        self.assertEqual(step_rc, 143)
        self.assertEqual(rc, ios_sim_enospc.FULL, err)
        self.assertIn("stopped the step. No space left on device", err)

    def test_a_full_volume_with_no_line_is_full_after_cleanup_frees_it(self) -> None:
        # The MUST of the review: the watch stopped the step on free space alone, cleanup removed the simulator set
        # (the space came back), and the verdict was lost. The watch keeps it for the cleanup's ask.
        readable, line, kid_gone, watch_alive, rc, err, step_rc = self._cases["full_no_line"]
        self.assertTrue(readable, "the step did not enter its TERM trap")
        self.assertEqual(line, "cleanup\n")
        self.assertTrue(kid_gone, "the step's child kept running")
        self.assertTrue(watch_alive, "the watch exited before cleanup asked")
        self.assertEqual(step_rc, 143)
        self.assertEqual(rc, ios_sim_enospc.FULL, err)
        self.assertIn("MiB free on the volume", err)

    def test_an_ask_with_no_full_disk_says_whether_a_volume_was_low(self) -> None:
        watch_alive, rc, _ = self._cases["ask_clean"]
        self.assertTrue(watch_alive, "the watch exited before cleanup asked")
        self.assertEqual(rc, 0)
        still_running, watch_alive, rc, _ = self._cases["ask_low"]
        self.assertTrue(still_running)
        self.assertTrue(watch_alive, "the watch exited before cleanup asked")
        self.assertEqual(rc, ios_sim_enospc.LOW)

    def test_the_watch_says_it_after_the_stop(self) -> None:
        # Its line can go to a log on the full disk: a failed write must not keep it from stopping the step.
        src = TOOL.read_text()
        body = src[src.index("def watch("):src.index("def main(")]
        self.assertLess(body.index("stop(a.pid, a.grace)"), body.index("say(f\"ios_sim_enospc: the disk is full"))
        with mock.patch("builtins.print", side_effect=OSError(28, "No space left on device")):
            ios_sim_enospc.say("x")  # dropped, no raise

    def test_watch_ends_with_its_step(self) -> None:
        rc, stderr = self._cases["ends_with_step"]
        self.assertEqual(rc, 0, stderr)


class Wiring(unittest.TestCase):
    """cleanup's watch ask and full-disk block, run as the script runs them."""

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="enospc-wiring-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        site_dir = base_dir / "site"
        site_dir.mkdir()
        (site_dir / "sitecustomize.py").write_text(SITE)
        src = SIM.read_text()
        ask_m = _ASK_RE.search(src)
        verdict_m = _VERDICT_RE.search(src)
        cls._blocks_cache = (ask_m.group(1), verdict_m.group(1)) if (ask_m and verdict_m) else None
        cls._wiring_cases: dict[str, tuple[int, str]] = {}
        if cls._blocks_cache is not None:
            ask, verdict = cls._blocks_cache
            specs = (
                ("watch_stop", 143, "", "", 28, 50 << 30),
                ("failed_low", 1, "xcodebuild: error: No space left on device\n", "", 27, 50 << 30),
                ("install_err", 65, "", CMUX10S, None, 100 << 20),
                ("other_red", 1, "Test Case failed\n", "", 0, 50 << 30),
                ("other_quoted", 1, "warning: \"No space left on device (os error 28)\"\n", "", 0, 50 << 30),
                ("other_green", 0, "No space left on device\n", "", 28, 50 << 30),
                ("other_no_watch", 1, "Test Case failed\n", "", None, 50 << 30),
            )
            prepared = []
            for name, result, log, install_err, watch_rc, free in specs:
                d = base_dir / name
                work = d / "work"
                work.mkdir(parents=True)
                (work / "step.log").write_text(log)
                free_file = d / "free"
                free_file.write_text(str(free))
                watch = (f"(trap 'exit {watch_rc}' TERM; while :; do sleep 0.1; done) & enospc_watch=$!\nsleep 0.3\n"
                         if watch_rc is not None else "enospc_watch=\"\"\n")
                script = ("note() { printf '%s\\n' \"$*\" >>\"$work/summary\"; }\n" + watch +
                          f"cleanup() {{\n  local result={result} enospc_line=\"\" enospc_said=0\n{ask}{verdict}"
                          "  [[ -z \"$enospc_line\" ]] || exit 75\n  return \"$result\"\n}\n"
                          "trap cleanup EXIT\nexit $0\n").replace("python3 -I ", "python3 ")
                env = dict(os.environ, work=str(work), simctl_install_err=install_err,
                           PYTHONPATH=str(site_dir), FAKE_FREE_FILE=str(free_file), PYTHONDONTWRITEBYTECODE="1")
                prepared.append((name, result, script, work, env))

            def exec_wiring(item):
                name, result, script, work, env = item
                r = subprocess.run(["bash", "-c", script, str(result)], cwd=ROOT, capture_output=True, text=True,
                                   env=env, timeout=60, stdin=subprocess.DEVNULL)
                summary = (work / "summary").read_text() if (work / "summary").exists() else ""
                return name, (r.returncode, summary)

            workers = min(4, max(2, _usable_cpus()))
            with ThreadPoolExecutor(max_workers=workers) as pool:
                cls._wiring_cases = dict(pool.map(exec_wiring, prepared))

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
        self.blocks()
        rc, summary = self._wiring_cases["watch_stop"]
        self.assertEqual(rc, 75)
        self.assertIn("host fault: the disk is full (No space left on device): the full-disk watch stopped the step",
                      summary)

    def test_a_failed_step_on_a_full_disk_is_no_verdict(self) -> None:
        self.blocks()
        rc, summary = self._wiring_cases["failed_low"]
        self.assertEqual(rc, 75)
        self.assertIn("host fault: the disk is full (No space left on device): xcodebuild", summary)
        self.assertEqual(self._wiring_cases["install_err"][0], 75)

    def test_other_ends_keep_their_exit(self) -> None:
        self.blocks()
        self.assertEqual(self._wiring_cases["other_red"], (1, ""))
        # A full-disk line on a host that never ran low: a quoted source line or a test's output, the step's own red.
        self.assertEqual(self._wiring_cases["other_quoted"], (1, ""))
        self.assertEqual(self._wiring_cases["other_green"], (0, ""))
        self.assertEqual(self._wiring_cases["other_no_watch"], (1, ""))


if __name__ == "__main__":
    unittest.main()
