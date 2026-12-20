#!/usr/bin/env python3
"""scripts/ci/acpmux_soak.py against a stub acpmux: a hung call or a stall file fails, a daemon that never
starts could not run, an acpmux that answers passes (cmux#65717). A hang keeps its evidence: the daemon's
threads taken while the call still waits, the call's stderr, and daemon.log's tail in the log (NIGHTLY
4687915490001's soak said only which 8 sends hung)."""
from __future__ import annotations

import contextlib
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SOAK = ROOT / "scripts" / "ci" / "acpmux_soak.py"


def load_soak_module():
    spec = importlib.util.spec_from_file_location("acpmux_soak_under_test", SOAK)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# A macOS `sample` file, cut down: header, call graph, the recursive totals, the top-of-stack sort, the
# binary images. Only the top-of-stack sort and the call graph reach the step log.
SAMPLE = """Analysis of sampling acpmux (pid 4242) every 1 millisecond
Process:         acpmux [4242]
Path:            /tmp/bin/acpmux

Call graph:
    2000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 2000 start  (in dyld) + 1  [0x1]
    + ! 2000 main  (in acpmux) + 2  [0x2]
    2000 Thread_2: tokio-runtime-worker
    + 2000 inbox_load  (in acpmux) + 3  [0x3]

Total number in stack (recursive counted multiple, when >=5):
        5       __psynch_mutexwait  (in libsystem_kernel.dylib) + 0  [0x4]

Sort by top of stack, same collapsed (when >= 5):
        __psynch_cvwait  (in libsystem_kernel.dylib)        2000
        __psynch_mutexwait  (in libsystem_kernel.dylib)        2000

Binary Images:
       0x100000000 -        0x100ffffff +acpmux (0) <00000000-0000-0000-0000-000000000000> /tmp/bin/acpmux
"""

# STUB_MODE: ok (every call answers), hang (a history read after a restart never answers, as
# NIGHTLY 4614691423701's acpmux did), sendhang (a send after a restart never answers, as NIGHTLY
# 4687915490001's soak saw), cancelhang (a `session cancel`, sent only in the load phase, never
# answers), stall (answers, and its runtime stall recorder wrote a file), down (the daemon never
# starts), slowturn (each first `new` answers in 3 s, past --call-seconds 2, as a loaded Mac's first turns
# did in nightly run 47089471319), turnlost (each first `new` gives up on its turn: exit 3, as the CLI's
# `--timeout` does when no agent answers). `daemon status --json` says a startup whose login environment took 9.9 s. A started daemon is a sleeping process of its own session, its pid in daemon.pid, as
# acpmux writes it; a stop ends it.
STUB = r'''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
mode = os.environ["STUB_MODE"]
home = os.environ["ACPMUX_HOME"]
args = sys.argv[1:]
pidfile = os.path.join(home, "daemon.pid")
assert not any(k.startswith("CMUX_") for k in os.environ), "the caller's cmux variables reach the daemon"
if args[:1] == ["--version"]:
    print("acpmux 0 (stub)"); sys.exit(0)
if mode == "ok" and args[:2] == ["daemon", "start"]:
    # Observe the real temporary home before every daemon start, including restarts.
    choice = os.path.join(home, "harness-auto-update.json")
    with open(sys.argv[0] + ".choices", "a") as record:
        with open(os.path.join(home, "config.json")) as cfg:
            ids = list(json.load(cfg)["harnesses"])
        with open(choice if os.path.isfile(choice) else os.devnull) as settings:
            print(json.dumps([ids, json.loads(settings.read() or "{}")]), file=record)
if args[:2] in (["daemon", "start"], ["daemon", "status"]):
    if mode == "down":
        sys.exit(1)
    if args[1] == "status" and "--json" in args:
        print(json.dumps({"gauges": {"startup": [
            {"name": "socket ready", "atMs": 2000, "ms": 0},
            {"name": "login environment", "atMs": 2100, "ms": 9900},
            {"name": "agents may spawn", "atMs": 12000, "ms": 0}]}}))
        sys.exit(0)
    if mode == "leak" and args[1] == "start":
        stray = subprocess.Popen([sys.executable, "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(120)"],
                                 cwd=home, start_new_session=True, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        with open(sys.argv[0] + ".leaked", "a") as record:
            print(stray.pid, file=record)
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
hung = {"hang": "history", "sendhang": "send", "cancelhang": "session"}.get(mode)
if args[:1] == [hung] and os.path.exists(os.path.join(home, "restarted")):
    sys.stderr.write("stub: waiting on the daemon\n"); sys.stderr.flush()
    time.sleep(30)
if mode == "slowturn" and args[:1] == ["new"]:
    time.sleep(3)
if mode == "turnlost" and args[:1] == ["new"]:
    sys.stderr.write("turn timed out\n"); sys.exit(3)
if mode == "stall":
    os.makedirs(os.path.join(home, "stalls"), exist_ok=True)
    open(os.path.join(home, "stalls", "stall-1.txt"), "w").write("stacks")
sys.exit(0)
'''


def alive(pid: int) -> bool:
    """A process that exists and is no zombie (a reaped child of init is gone; ps shows a zombie as Z)."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True,
                           stdin=subprocess.DEVNULL, timeout=30).stdout.strip()
    return bool(state) and not state.startswith("Z")


class AcpmuxSoakTests(unittest.TestCase):
    _PREWARM_MODES = ("ok", "sendhang", "hang", "slowturn", "turnlost", "stall", "down")

    @staticmethod
    def _exec_soak(mode: str) -> tuple[Path, int, str, Path, str]:
        tmp = Path(tempfile.mkdtemp())
        try:
            stub = tmp / "acpmux"
            stub.write_text(STUB)
            stub.chmod(0o755)
            env = dict(os.environ, STUB_MODE=mode, CMUX_SOCKET_PATH="/nowhere", ACPMUX_HOME="/nowhere")
            out = tmp / "out"
            done = subprocess.run([sys.executable, "-I", str(SOAK), "--acpmux", str(stub), "--out", str(out),
                                   "--chats", "2", "--rounds", "1", "--load", "0", "--call-seconds", "2"],
                                  env=env, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
            report_json = (out / "report.json").read_text()
            return tmp, done.returncode, report_json, out, done.stderr
        except BaseException:
            shutil.rmtree(tmp, True)
            raise

    @classmethod
    def setUpClass(cls):
        cls.observations = {}
        with ThreadPoolExecutor(max_workers=len(cls._PREWARM_MODES)) as pool:
            results = list(pool.map(cls._exec_soak, cls._PREWARM_MODES))
        for mode, (tmp, status, report_json, out, stderr) in zip(cls._PREWARM_MODES, results):
            cls.addClassCleanup(shutil.rmtree, tmp, True)
            cls.observations[mode] = (status, report_json, out, stderr)

    def _assert_ok_choices(self, out: Path) -> None:
        rows = (out.parent / "acpmux.choices").read_text().splitlines()
        self.assertTrue(rows)
        for row in rows:
            self.assertEqual(json.loads(row), [["soak"], {"off": ["soak"]}])

    def soak(self, mode: str, *, class_lifetime: bool = False) -> tuple[int, dict, Path]:
        tmp, status, report_json, out, stderr = self._exec_soak(mode)
        cleanup = self.addClassCleanup if class_lifetime else self.addCleanup
        cleanup(shutil.rmtree, tmp, True)
        if mode == "ok":
            self._assert_ok_choices(out)
        self.stderr = stderr
        return status, json.loads(report_json), out

    def observe(self, mode: str) -> tuple[int, dict, Path]:
        """Share the read-only evidence of an identical fixture run, not a live daemon."""
        if mode not in self.observations:
            status, report, out = self.soak(mode, class_lifetime=True)
            self.observations[mode] = (status, json.dumps(report), out, self.stderr)
        status, report_json, out, self.stderr = self.observations[mode]
        if mode == "ok":
            self._assert_ok_choices(out)
        return status, json.loads(report_json), out

    def test_reused_soak_receipt_is_independent(self) -> None:
        status, report, out = self.observe("ok")
        expected = json.dumps(report)
        stderr = self.stderr
        report["verdict"] = "caller edit"
        with mock.patch.object(self, "soak", side_effect=AssertionError("repeated process launch")):
            again_status, again, again_out = self.observe("ok")
        self.assertEqual((again_status, json.dumps(again), again_out, self.stderr),
                         (status, expected, out, stderr))
        self.assertTrue((out / "report.json").is_file())

    def test_what_the_soak_started_is_gone_when_it_returns(self) -> None:
        """Runs 49045229526 and 49140538771 (2026-12-13): the soak's harness updater left `brew upgrade` running in
        the soak's home past `daemon stop --end-agents`, and "Refuse stray processes before the Sparkle key" failed
        the nightly on it. The soak ends what it started, even what ignores SIGTERM, and says so."""
        status, report, out = self.soak("leak")
        self.assertEqual(status, 0, report)
        leaked = [int(line) for line in (out.parent / "acpmux.leaked").read_text().split()]
        self.assertTrue(leaked)
        for pid in leaked:
            with self.subTest(pid=pid):
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline and alive(pid):
                    time.sleep(0.1)
                self.assertFalse(alive(pid), f"pid {pid} outlived the soak")
        self.assertEqual(sorted(row["pid"] for row in report["leftovers"]), sorted(leaked))

    def test_an_acpmux_that_answers_passes(self) -> None:
        status, report, _ = self.observe("ok")
        self.assertEqual(status, 0, report)
        self.assertEqual(report["verdict"], "pass")

    def test_a_call_that_never_answers_after_a_restart_fails(self) -> None:
        status, report, _ = self.observe("hang")
        self.assertEqual(status, 1, report)
        self.assertEqual(report["verdict"], "stall")
        self.assertTrue(any(h["call"].startswith("history ") for h in report["hangs"]), report)

    def test_a_hang_keeps_the_daemons_threads_the_calls_stderr_and_the_logs_tail(self) -> None:
        status, report, out = self.observe("sendhang")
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

    def test_a_first_turn_slower_than_a_call_but_within_its_turn_bound_passes(self) -> None:
        # Nightly run 47089471319: 8 first `new ... hello` turns past 20 s on a loaded Mac whose spawn gate
        # opened 10 s after them, the daemon answering all along. A turn is bounded as a turn.
        status, report, _ = self.observe("slowturn")
        self.assertEqual(status, 0, report)
        self.assertEqual(report["verdict"], "pass")
        self.assertEqual(report["hangs"], [])

    def test_each_start_records_the_daemons_slow_startup_phases(self) -> None:
        status, report, _ = self.observe("ok")
        self.assertEqual(status, 0, report)
        # The first start and the one restart (--rounds 1).
        self.assertEqual(len(report["starts"]), 2, report)
        for start in report["starts"]:
            self.assertEqual(start["agents_may_spawn_ms"], 12000)
            self.assertEqual([p["name"] for p in start["slow"]], ["login environment"])

    def test_a_hang_names_where_startup_stood(self) -> None:
        status, report, _ = self.observe("sendhang")
        self.assertEqual(status, 1, report)
        capture = report["capture"]
        # Read whatever the stacks did: `sample` may not read the stub's process.
        self.assertEqual(capture["startup"]["agents_may_spawn_ms"], 12000, capture)
        self.assertIn("login environment", self.stderr)

    def test_a_first_turn_that_never_answers_is_a_hang(self) -> None:
        # The longer turn bound must not let a daemon that takes chats and never starts their agents pass.
        status, report, _ = self.observe("turnlost")
        self.assertEqual(status, 1, report)
        self.assertTrue(report["hangs"] and all(h.get("turn_timeout") for h in report["hangs"]), report)
        self.assertIn("turn timed out", report["hangs"][0]["stderr"])

    def test_a_soak_that_passes_takes_no_capture(self) -> None:
        status, report, _ = self.observe("ok")
        self.assertEqual(status, 0, report)
        self.assertIsNone(report["capture"])
        self.assertNotIn("daemon.log", self.stderr)

    def test_a_runtime_stall_file_fails_and_is_kept(self) -> None:
        status, report, out = self.observe("stall")
        self.assertEqual(status, 1, report)
        self.assertEqual(report["stall_files"], ["stall-1.txt"])
        self.assertTrue((out / "stall-1.txt").exists())

    def test_a_daemon_that_never_starts_could_not_run(self) -> None:
        status, report, _ = self.observe("down")
        self.assertEqual(status, 3, report)
        self.assertEqual(report["verdict"], "cannot-run")


class SampleSummaryTests(unittest.TestCase):
    """What of a macOS `sample` file reaches the step log: the only copy of the stacks after the job ends."""

    def test_the_top_of_stack_sort_comes_first_then_the_call_graph_and_no_images(self) -> None:
        lines = load_soak_module().sample_summary(SAMPLE, 1500)
        self.assertTrue(lines[0].startswith("Sort by top of stack"), lines)
        self.assertIn("__psynch_mutexwait", "\n".join(lines[:3]))
        graph = lines.index("Call graph:")
        self.assertGreater(graph, 0)
        self.assertIn("inbox_load", "\n".join(lines[graph:]))
        text = "\n".join(lines)
        for left_out in ("Binary Images", "0x100000000", "Process:", "Total number in stack"):
            self.assertNotIn(left_out, text)

    def test_the_summary_keeps_to_its_limit(self) -> None:
        self.assertEqual(len(load_soak_module().sample_summary(SAMPLE, 3)), 3)

    def test_a_file_without_those_sections_keeps_its_first_lines(self) -> None:
        self.assertEqual(load_soak_module().sample_summary("one\ntwo\nthree\n", 2), ["one", "two"])


class EvidenceTests(unittest.TestCase):
    """What a failed soak prints into the step log, the only copy left after the job."""

    def evidence(self, platform: str) -> str:
        module = load_soak_module()
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        soak = module.Soak("/nonexistent/acpmux", root, 2, root / "out")
        stalls = soak.home / "stalls"
        stalls.mkdir()
        (stalls / "stall-1.txt").write_text(SAMPLE)
        (soak.home / "daemon.log").write_text("::error::a daemon line that looks like a workflow command\n")
        said = io.StringIO()
        with mock.patch.object(module.sys, "platform", platform), contextlib.redirect_stderr(said):
            soak.evidence(soak.stalls())
        return said.getvalue()

    def test_a_macos_stall_capture_prints_its_stuck_threads_not_its_header(self) -> None:
        text = self.evidence("darwin")
        stall = text[text.index("stall capture stall-1.txt"):]
        self.assertLess(stall.index("Sort by top of stack"), stall.index("Call graph:"))
        self.assertNotIn("Process:", stall)
        self.assertNotIn("Binary Images", stall)

    def test_a_linux_stall_capture_prints_its_raw_lines(self) -> None:
        self.assertIn("Process:", self.evidence("linux"))

    def test_workflow_commands_are_off_while_the_evidence_prints(self) -> None:
        lines = self.evidence("linux").splitlines()
        self.assertTrue(lines[0].startswith("::stop-commands::"), lines[0])
        token = lines[0].split("::")[2]
        self.assertEqual(lines[-1], f"::{token}::")
        self.assertIn("  ::error::a daemon line that looks like a workflow command", lines)


class SlowCaptureTests(unittest.TestCase):
    """A capture can take longer than the load phase's joins and than the other hung calls' deadlines: the
    hang still fails the soak, and every hung client stays until the capture ends."""

    def run_soak(self, mode: str, capture_seconds: float, **kwargs) -> tuple[int, dict, list[float], float]:
        module = load_soak_module()
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        stub = tmp / "acpmux"
        stub.write_text(STUB)
        stub.chmod(0o755)
        out = tmp / "out"
        ended: list[float] = []

        def slow_capture(soak, capture: dict) -> None:
            time.sleep(capture_seconds)
            capture["error"] = "slowed by the test"
            ended.append(time.monotonic())

        kills: list[float] = []
        real_terminate = module.terminate_tree  # a hung client's whole tree is stopped (ci_process_tree)

        def kill(proc, *args, **kwargs):
            kills.append(time.monotonic())
            return real_terminate(proc, *args, **kwargs)

        with mock.patch.dict(os.environ, {"STUB_MODE": mode}), \
                mock.patch.object(module.Soak, "_capture", slow_capture), \
                mock.patch.object(module, "terminate_tree", kill), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            status = module.soak(str(stub), out, call_seconds=2, **kwargs)
        report = json.loads((out / "report.json").read_text())
        self.assertEqual(len(ended), 1, "one capture per soak")
        return status, report, kills, ended[0]

    def test_a_load_phase_hang_whose_capture_outlasts_the_joins_still_fails(self) -> None:
        # The cancel hangs 2 s into the load phase and its capture takes 12 s: the phase ends at 3 s and its
        # joins give up at 10. Recorded only after the capture, this hang came out a pass.
        status, report, _, _ = self.run_soak("cancelhang", 12, chats=2, rounds=1, load=3)
        self.assertEqual(status, 1, report)
        self.assertEqual(report["verdict"], "stall")
        hang = next(h for h in report["hangs"] if h["call"].startswith("session cancel "))
        self.assertIn("stub: waiting on the daemon", hang["stderr"])
        self.assertEqual(report["capture"]["error"], "slowed by the test")

    def test_calls_that_hang_together_are_held_until_the_capture_ends(self) -> None:
        status, report, kills, capture_ended = self.run_soak("sendhang", 4, chats=3, rounds=1, load=0)
        self.assertEqual(status, 1, report)
        self.assertGreaterEqual(len([h for h in report["hangs"] if h["call"].startswith("send ")]), 3, report)
        self.assertTrue(kills, "the hung clients were killed")
        self.assertGreaterEqual(min(kills), capture_ended, "a hung client was killed while the capture ran")


if __name__ == "__main__":
    unittest.main()
