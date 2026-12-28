#!/usr/bin/env python3
"""Regression tests for scripts/ci/hung_test_watchdog.py."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
import pathlib
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "hung_test_watchdog.py"

spec = importlib.util.spec_from_file_location("hung_test_watchdog", SCRIPT)
watchdog = importlib.util.module_from_spec(spec)
assert spec.loader is not None
# dataclasses resolves annotations through sys.modules.
sys.modules[spec.name] = watchdog
spec.loader.exec_module(watchdog)
# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", ROOT / "tests" / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def progress_after(output: str) -> "watchdog.InFlight":
    progress = watchdog.TestProgress(clock=lambda: 0.0)
    for line in textwrap.dedent(output).strip("\n").splitlines():
        progress.feed(line)
    return progress.in_flight()


def names(items: list) -> list[str]:
    return [item.name for item in items]


class TestProgressParserTests(unittest.TestCase):
    def test_finished_tests_leave_nothing_in_flight(self) -> None:
        state = progress_after("""
            ◇ Test run started.
            ↳ Testing Library Version: 1902
            ◇ Suite MobileShellAltScreenNoticeTests started.
            ◇ Test firstPasses() started.
            ✔ Test firstPasses() passed after 0.004 seconds.
            ◇ Test secondFails() started.
            ✘ Test secondFails() recorded an issue at A.swift:9:5: Expectation failed: 1 == 2
            ✘ Test secondFails() failed after 0.010 seconds with 1 issue.
            ◇ Test knownIssue() started.
            ✔ Test knownIssue() passed after 0.002 seconds with 1 known issue.
            ✘ Suite MobileShellAltScreenNoticeTests failed after 0.020 seconds with 1 issue.
            ✘ Test run with 3 tests in 1 suite failed after 0.021 seconds with 1 issue.
        """)
        self.assertEqual(state.tests, [])
        self.assertEqual(state.suites, [])

    def test_unfinished_test_and_its_suite_are_reported(self) -> None:
        state = progress_after("""
            ◇ Suite MobileShellAltScreenNoticeTests started.
            ◇ Test alternateScreenNotifies() started.
            ✔ Test alternateScreenNotifies() passed after 0.004 seconds.
            ◇ Test sameActiveScreenRenderGridDoesNotNotifyAlternateScreenObservers() started.
        """)
        self.assertEqual(
            names(state.tests),
            ["sameActiveScreenRenderGridDoesNotNotifyAlternateScreenObservers()"],
        )
        self.assertEqual(names(state.suites), ["MobileShellAltScreenNoticeTests"])
        self.assertEqual(
            watchdog.hung_summary(state),
            "while running sameActiveScreenRenderGridDoesNotNotifyAlternateScreenObservers() "
            "(suite MobileShellAltScreenNoticeTests)",
        )

    def test_parameterized_test_cases_are_not_misread_as_hung_tests(self) -> None:
        state = progress_after("""
            ◇ Test rejectsPeerAddresses(_:) started.
            ◇ Test case passing 1 argument addresses → ["100.64.0.234", "203.0.113.10"] to rejectsPeerAddresses(_:) started.
            ◇ Test case passing 1 argument addresses → ["not-an-address"] to rejectsPeerAddresses(_:) started.
            ✔ Test rejectsPeerAddresses(_:) with 2 test cases passed after 0.146 seconds.
            ◇ Test decodes(url:kind:) started.
            ◇ Test case passing 2 arguments url → "a", kind → .b to decodes(url:kind:) started.
            ✘ Test decodes(url:kind:) recorded an issue with 2 arguments url → "a", kind → .b at D.swift:3:1: Expectation failed
            ✘ Test decodes(url:kind:) with 1 test case failed after 0.010 seconds with 1 issue.
        """)
        self.assertEqual(state.tests, [])

    def test_unfinished_parameterized_test_names_its_last_case(self) -> None:
        # The argument value itself contains " to ", which a split on the last
        # " to " would take as the test name.
        state = progress_after("""
            ◇ Test maps(input:) started.
            ◇ Test case passing 1 argument input → "a to b" to maps(input:) started.
            ◇ Test case passing 1 argument input → "c to maps(input:)" to maps(input:) started.
        """)
        self.assertEqual(names(state.tests), ["maps(input:)"])
        self.assertEqual(state.tests[0].cases_started, 2)
        self.assertEqual(
            state.tests[0].last_case,
            'passing 1 argument input → "c to maps(input:)"',
        )
        report = "\n".join(watchdog.format_report(state, 0.0))
        self.assertIn("last of 2 started case(s)", report)
        self.assertNotIn("case passing", watchdog.hung_summary(state))

    def test_display_names_and_skips(self) -> None:
        state = progress_after("""
            ◇ Test "multiple binary-only changes use the plural file count" started.
            ✔ Test "multiple binary-only changes use the plural file count" passed after 0.005 seconds.
            ➜ Test exportUsesJapaneseCatalogCopy() skipped: "Command-line SwiftPM copies string catalogs"
            ➜ Test plainSkip() skipped.
            ◇ Test "waits for a reply" started.
        """)
        self.assertEqual(names(state.tests), ['"waits for a reply"'])

    def test_issue_text_that_looks_like_a_finish_does_not_close_the_test(self) -> None:
        state = progress_after("""
            ◇ Test pollsUntilReady() started.
            ✘ Test pollsUntilReady() recorded an issue at P.swift:1:1: Issue: step passed after 3 seconds.
        """)
        self.assertEqual(names(state.tests), ["pollsUntilReady()"])

    def test_same_name_in_two_suites_is_counted_per_start(self) -> None:
        state = progress_after("""
            ◇ Test roundTrips() started.
            ◇ Test roundTrips() started.
            ✔ Test roundTrips() passed after 0.001 seconds.
        """)
        self.assertEqual(names(state.tests), ["roundTrips()"])
        self.assertEqual(state.tests[0].line, 2)

    def test_ansi_colored_output_is_parsed(self) -> None:
        state = progress_after(
            "\x1b[1;90m◇\x1b[0m Test \x1b[1mcolored()\x1b[0m started.\r\n"
            "\x1b[1;90m◇\x1b[0m Test stuck() started.\n"
            "\x1b[1;32m✔\x1b[0m Test \x1b[1mcolored()\x1b[0m passed after 0.001 seconds.\n"
        )
        self.assertEqual(names(state.tests), ["stuck()"])

    def test_xctest_current_case_on_darwin_and_linux(self) -> None:
        state = progress_after("""
            Test Suite 'All tests' started at 2026-09-23 14:54:55.001.
            Test Case '-[BonsplitTests.BonsplitTests testClips]' started.
            Test Case '-[BonsplitTests.BonsplitTests testClips]' passed (0.002 seconds).
            Test Case '-[BonsplitTests.BonsplitTests testSkips]' started.
            Test Case '-[BonsplitTests.BonsplitTests testSkips]' skipped (0.001 seconds).
            Test Case 'LinuxTests.testWaits' started at 2026-09-23 14:54:55.100
            Test Case '-[BonsplitTests.BonsplitTests testHangs]' started.
            Test Case 'LinuxTests.testWaits' failed (0.5 seconds)
        """)
        self.assertEqual(names(state.xctest_cases), ["-[BonsplitTests.BonsplitTests testHangs]"])
        self.assertEqual(
            watchdog.hung_summary(state),
            "while running -[BonsplitTests.BonsplitTests testHangs]",
        )

    def test_xcodebuild_simulator_case_lines_are_progress(self) -> None:
        # xcodebuild's own line per Swift Testing test on a simulator (not -quiet), lower-case "case".
        progress = watchdog.TestProgress(clock=lambda: 0.0)
        progress.feed("Testing started")
        self.assertFalse(progress.testing)
        progress.feed("Test case 'LinkRecoveryTests/resume()' passed on 'iPhone 17 Pro - CmuxMobileKit-Package (4121)' (0.2 seconds)")
        progress.feed("Test case 'PairingRetryTests/retries()' failed on 'iPhone 17 Pro' (1.5 seconds)")
        self.assertTrue(progress.testing)
        self.assertEqual(progress.events, 2)
        self.assertEqual(progress.in_flight().xctest_cases, [])

    def test_nothing_in_flight_names_the_last_output(self) -> None:
        state = progress_after("""
            [882/884] Compiling CmuxMobileShell Shell.swift
        """)
        self.assertEqual(
            watchdog.hung_summary(state),
            "no test was in flight; last output: [882/884] Compiling CmuxMobileShell Shell.swift",
        )

    def test_summary_bounds_the_named_tests(self) -> None:
        state = progress_after("\n".join(f"◇ Test t{index}() started." for index in range(8)))
        self.assertEqual(
            watchdog.hung_summary(state),
            "while running t0(), t1(), t2(), t3(), t4() and 3 more",
        )

    def test_build_output_does_not_arm_the_stall_clock(self) -> None:
        progress = watchdog.TestProgress(clock=lambda: 0.0)
        for line in ("[1/3] Compiling CmuxTerminal A.swift", "[2/3] Linking CmuxTerminalPackageTests"):
            progress.feed(line)
        self.assertFalse(progress.testing)
        self.assertEqual(progress.events, 0)
        progress.feed("Build complete! (1.41s)")
        self.assertTrue(progress.testing)
        for line in (
            "Test Suite 'All tests' started at 2026-09-27 05:07:30.309.",
            "◇ Test a() started.",
            "✘ Test a() recorded an issue at A.swift:1:1: Expectation failed",
            "Test Case '-[X.Y testZ]' started.",
            "still working",
        ):
            progress.feed(line)
        self.assertEqual(progress.events, 5)

    def test_stalled_summary_names_unfinished_tests(self) -> None:
        state = progress_after("""
            ◇ Suite "Clipboard write capture" started.
            ◇ Test selectionWritesRoundTripThroughSelectionPasteboard() started.
        """)
        self.assertEqual(
            watchdog.stalled_summary(state),
            'selectionWritesRoundTripThroughSelectionPasteboard() (suite "Clipboard write capture")',
        )
        self.assertEqual(
            watchdog.stalled_summary(progress_after("Build complete! (1.41s)")),
            "no test in flight (last output: Build complete! (1.41s))",
        )

    def test_annotation_escaping(self) -> None:
        self.assertEqual(watchdog.escape_annotation("a%b\nc\r"), "a%25b%0Ac%0D")
        self.assertEqual(watchdog.escape_property("Hung: a,b"), "Hung%3A a%2Cb")


def fake_test_command(body: str) -> list[str]:
    return [sys.executable, "-u", "-c", textwrap.dedent(body)]


def wait_for_exit(pid: int, seconds: float = 5.0) -> bool:
    return process_gone.died(pid, within=seconds)

def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4



class WatchdogProcessTests(unittest.TestCase):
    @staticmethod
    def _write_fake_sample(directory: pathlib.Path) -> pathlib.Path:
        calls = directory / "sample-calls.txt"
        fake = directory / "sample"
        fake.write_text(
            "#!/bin/sh\n"
            f"echo \"$@\" >> '{calls}'\n"
            "while [ $# -gt 0 ]; do\n"
            "  if [ \"$1\" = -file ]; then shift; echo \"FAKE STACK REPORT\" > \"$1\"; fi\n"
            "  shift\n"
            "done\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)
        return calls

    @classmethod
    def _prepare_case(
        cls,
        base_dir: pathlib.Path,
        name: str,
        *args: str,
        command: list[str],
        deadline: float = 30.0,
        with_sample: bool = False,
        strip_sample_from_path: bool = False,
        pid_file: pathlib.Path | None = None,
        outside_runner: pathlib.Path | None = None,
        log_file: pathlib.Path | None = None,
    ):
        temp = base_dir / name
        temp.mkdir(exist_ok=True)
        env = os.environ.copy()
        if strip_sample_from_path:
            env["PATH"] = os.pathsep.join(
                entry for entry in env["PATH"].split(os.pathsep)
                if not (pathlib.Path(entry) / "sample").exists()
            )
        else:
            env["PATH"] = f"{temp}:{env['PATH']}"
        calls = cls._write_fake_sample(temp) if with_sample else None
        return name, args, command, deadline, env, calls, pid_file, outside_runner, log_file

    @staticmethod
    def _exec_case(prepared):
        name, args, command, deadline, env, calls, pid_file, outside_runner, log_file = prepared
        outside = None
        if outside_runner is not None:
            outside = subprocess.Popen(
                [str(outside_runner), "600"], start_new_session=True, stdin=subprocess.DEVNULL
            )
        try:
            completed = subprocess.run(
                [sys.executable, str(SCRIPT), *args, "--", *command],
                cwd=ROOT,
                env=env,
                text=True,
                capture_output=True,
                timeout=deadline,
                stdin=subprocess.DEVNULL,
            )
            child_exited = None
            child_pid = None
            if pid_file is not None and pid_file.exists():
                child_pid = int(pid_file.read_text())
                child_exited = wait_for_exit(child_pid)
            outside_alive = (outside.poll() is None) if outside is not None else None
            outside_pid = outside.pid if outside is not None else None
            calls_text = calls.read_text(encoding="utf-8") if calls is not None and calls.exists() else None
            log_text = log_file.read_text(encoding="utf-8") if log_file is not None and log_file.exists() else None
            return name, {
                "completed": completed,
                "calls_text": calls_text,
                "child_pid": child_pid,
                "child_exited": child_exited,
                "outside_pid": outside_pid,
                "outside_alive": outside_alive,
                "log_text": log_text,
            }
        finally:
            if outside is not None:
                if outside.poll() is None:
                    outside.kill()
                outside.wait()

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = pathlib.Path(tempfile.mkdtemp(prefix="hung-watchdog-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        # Pre-create directories, symlinks, and executable `sample` stubs on the main thread
        # before spawning worker threads so no thread writes an executable while another forks.
        silence_dir = base_dir / "silence"
        silence_dir.mkdir()
        silence_pid = silence_dir / "child.pid"

        helper_dir = base_dir / "helper_pg"
        helper_dir.mkdir()
        helper_pid = helper_dir / "helper.pid"
        helper_bin = helper_dir / "swiftpm-testing-helper"
        os.symlink(shutil.which("sleep"), helper_bin)

        log_dir = base_dir / "exit_log"
        log_dir.mkdir()
        log_file = log_dir / "nested" / "tests.log"

        stall_dir = base_dir / "stall_fires"
        stall_dir.mkdir()
        stall_pid = stall_dir / "child.pid"

        outside_dir = base_dir / "outside_runner"
        outside_dir.mkdir()
        outside_runner = outside_dir / "sim-runner-xctest"
        os.symlink(shutil.which("sleep"), outside_runner)

        specs = (
            # Start the two longest sleep-based cases first so they overlap completely with the rest.
            cls._prepare_case(
                base_dir, "stall_clock",
                "--stall-seconds", "0.4", "--sample-seconds", "0",
                command=fake_test_command("""
                    import time
                    print("[1/3] Compiling CmuxTerminal A.swift")
                    time.sleep(0.55)
                    print("[2/3] Linking CmuxTerminalPackageTests")
                    time.sleep(0.55)
                    print("Build complete! (1.10s)")
                    for index in range(4):
                        print(f"◇ Test t{index}() started.")
                        time.sleep(0.2)
                        print(f"✔ Test t{index}() passed after 0.2 seconds.")
                    print("✔ Test run with 4 tests in 1 suite passed after 0.8 seconds.")
                """),
            ),
            cls._prepare_case(
                base_dir, "steady_output",
                "--silence-seconds", "1.0",
                command=fake_test_command("""
                    import time
                    for index in range(8):
                        print(f"◇ Test t{index}() started.")
                        time.sleep(0.2)
                        print(f"✔ Test t{index}() passed after 0.2 seconds.")
                """),
            ),
            cls._prepare_case(
                base_dir, "silence",
                "--silence-seconds", "1", "--label", "CmuxMobileShell",
                command=fake_test_command(f"""
                    import os, signal
                    open({str(silence_pid)!r}, "w").write(str(os.getpid()))
                    print("◇ Suite MobileShellAltScreenNoticeTests started.")
                    print("◇ Test passes() started.")
                    print("✔ Test passes() passed after 0.001 seconds.")
                    print("◇ Test sameActiveScreenRenderGridDoesNotNotifyAlternateScreenObservers() started.")
                    signal.pause()
                """),
                with_sample=True,
                pid_file=silence_pid,
            ),
            cls._prepare_case(
                base_dir, "block_buffered",
                "--silence-seconds", "0.5", "--sample-seconds", "0",
                command=[sys.executable, "-c", textwrap.dedent("""
                    import os, signal
                    print(f"stdout is a tty: {os.isatty(1)}")
                    print("◇ Test alreadyPassed() started.")
                    print("✔ Test alreadyPassed() passed after 0.001 seconds.")
                    print("◇ Test presenceRoutesForHiddenDuplicateRefreshOnlyTheEmittingRow() started.")
                    signal.pause()
                """)],
            ),
            cls._prepare_case(
                base_dir, "helper_pg",
                "--silence-seconds", "0.5",
                command=fake_test_command(f"""
                    import signal, subprocess
                    child = subprocess.Popen([{str(helper_bin)!r}, "600"], start_new_session=True)
                    open({str(helper_pid)!r}, "w").write(str(child.pid))
                    print("◇ Test stuck() started.")
                    signal.pause()
                """),
                with_sample=True,
                pid_file=helper_pid,
            ),
            cls._prepare_case(
                base_dir, "exit_log",
                "--silence-seconds", "5", "--log", str(log_file),
                command=fake_test_command("""
                    import sys
                    print("Test run with 1 test passed after 0.001 seconds.")
                    print("partial line without newline", end="")
                    sys.stderr.write("\\nstderr line\\n")
                    raise SystemExit(3)
                """),
                log_file=log_file,
            ),
            cls._prepare_case(
                base_dir, "signal_death",
                "--silence-seconds", "5",
                command=fake_test_command("""
                    import os, signal
                    # SIGUSR1 terminates without a core dump, which could take
                    # longer than the silence window on a loaded host.
                    os.kill(os.getpid(), signal.SIGUSR1)
                """),
            ),
            cls._prepare_case(
                base_dir, "total_timeout",
                "--timeout-seconds", "1", "--sample-seconds", "0", "--label", "ExampleSuite",
                command=fake_test_command("""
                    import time
                    print("Test Case '-[Example.Tests testLoops]' started.")
                    while True:
                        print("still working")
                        time.sleep(0.1)
                """),
            ),
            cls._prepare_case(
                base_dir, "stall_fires",
                "--stall-seconds", "1", "--timeout-seconds", "20", "--sample-seconds", "0", "--label", "CmuxTerminal",
                command=fake_test_command(f"""
                    import os, time
                    open({str(stall_pid)!r}, "w").write(str(os.getpid()))
                    print("Build complete! (1.41s)")
                    print("◇ Test passes() started.")
                    print("✔ Test passes() passed after 0.001 seconds.")
                    print("◇ Test selectionWritesRoundTripThroughSelectionPasteboard() started.")
                    while True:
                        print("log line from a stuck test")
                        time.sleep(0.1)
                """),
                pid_file=stall_pid,
            ),
            cls._prepare_case(
                base_dir, "outside_runner",
                "--silence-seconds", "0.5", "--sample-also", "sim-runner-xctest",
                command=fake_test_command("""
                    import signal
                    print("◇ Test stuck() started.")
                    signal.pause()
                """),
                with_sample=True,
                outside_runner=outside_runner,
            ),

            cls._prepare_case(
                base_dir, "detached_descendant",
                "--silence-seconds", "20",
                command=["/bin/sh", "-c", "sleep 30 & echo 'Test run with 1 test passed after 0.1 seconds.'"],
                deadline=10.0,
            ),
        )
        missing_sampler_spec = cls._prepare_case(
            base_dir, "missing_sampler",
            "--silence-seconds", "0.5",
            command=fake_test_command("""
                import signal
                print("◇ Test stuck() started.")
                signal.pause()
            """),
            strip_sample_from_path=True,
        )
        cls._cases = {}
        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for name, outcome in pool.map(cls._exec_case, specs):
                cls._cases[name] = outcome
        # Run the 0.5 s silence-window case after the pool drains so loaded cgroup-throttled
        # CI runners never contend with its short cold-start margin.
        _, cls._cases["missing_sampler"] = cls._exec_case(missing_sampler_spec)

    def setUp(self) -> None:
        self._temp = tempfile.TemporaryDirectory()
        self.temp = pathlib.Path(self._temp.name)
        self.env = os.environ.copy()
        # A fake `sample` stands in for the macOS tool; tests that expect no
        # sampling hide any real one behind an empty PATH entry first.
        self.env["PATH"] = f"{self.temp}:{self.env['PATH']}"

    def tearDown(self) -> None:
        self._temp.cleanup()

    def watchdog(
        self, *args: str, command: list[str], deadline: float = 30.0
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args, "--", *command],
            cwd=ROOT,
            env=self.env,
            text=True,
            capture_output=True,
            timeout=deadline, stdin=subprocess.DEVNULL
        )

    def install_fake_sample(self) -> pathlib.Path:
        return self._write_fake_sample(self.temp)

    def test_silence_names_the_hung_test_kills_it_and_fails(self) -> None:
        case = self._cases["silence"]
        completed = case["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout)
        self.assertIn(
            "::error title=Hung test in CmuxMobileShell::CmuxMobileShell timed out after 1s "
            "with no output, while running "
            "sameActiveScreenRenderGridDoesNotNotifyAlternateScreenObservers() "
            "(suite MobileShellAltScreenNoticeTests)",
            completed.stdout,
        )
        self.assertIn("Swift Testing tests started but not finished (1):", completed.stdout)
        self.assertNotIn("  passes()", completed.stdout)
        # The fake sampler found a process in the command's group.
        self.assertIn("FAKE STACK REPORT", completed.stdout)
        self.assertRegex(case["calls_text"] or "", r"^\d+ 3 -file ")
        self.assertTrue(case["child_exited"], "hung child survived")
        # "timed out" appears once, so log greps count one per stalled attempt.
        self.assertEqual(completed.stdout.count("timed out"), 1, completed.stdout)

    def test_block_buffered_test_output_still_names_the_running_test(self) -> None:
        # No `-u` and no flush: through a pipe this Python child block-buffers
        # stdout, as the Swift Testing helper does, and the stall would leave
        # the report naming nothing (or a test that already finished). On the
        # watchdog's pseudo-terminal it is line-buffered.
        completed = self._cases["block_buffered"]["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout)
        self.assertIn("stdout is a tty: True", completed.stdout)
        self.assertIn(
            "while running presenceRoutesForHiddenDuplicateRefreshOnlyTheEmittingRow()",
            completed.stdout,
        )
        self.assertNotIn("\r\n", completed.stdout)

    def test_terminal_defaults_keep_output_line_oriented_unless_set(self) -> None:
        probe = fake_test_command("""
            import os
            print(os.environ.get("TERM"), os.environ.get("NO_COLOR"))
        """)
        self.env.pop("TERM", None)
        self.env.pop("NO_COLOR", None)
        defaulted = self.watchdog("--silence-seconds", "5", command=probe)
        self.assertEqual(defaulted.stdout, "dumb 1\n")
        self.env["TERM"] = "xterm-256color"
        self.env["NO_COLOR"] = ""
        kept = self.watchdog("--silence-seconds", "5", command=probe)
        self.assertEqual(kept.stdout, "xterm-256color \n")

    def test_test_helper_in_its_own_process_group_is_sampled_and_killed(self) -> None:
        # SwiftPM starts swiftpm-testing-helper in a new process group, so
        # killpg on the command alone leaves the hung helper running.
        case = self._cases["helper_pg"]
        completed = case["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout)
        pid = case["child_pid"]
        self.assertIsNotNone(pid)
        # The helper matched the test-process pattern, so only it was sampled.
        self.assertEqual((case["calls_text"] or "").split()[0], str(pid))
        self.assertTrue(case["child_exited"], "helper outside the process group survived")

    def test_steady_output_slower_than_the_window_in_total_passes(self) -> None:
        completed = self._cases["steady_output"]["completed"]
        # Eight 0.5 s tests span more than the 3 s window, yet all finish. The
        # window starts at spawn, so it also absorbs interpreter startup on a
        # loaded host.
        self.assertEqual(completed.returncode, 0, completed.stdout)
        self.assertEqual(completed.stdout.count(" passed after 0.2 seconds."), 8)
        self.assertNotIn("::error", completed.stdout)

    def test_exit_status_and_output_pass_through_and_log_is_written(self) -> None:
        case = self._cases["exit_log"]
        completed = case["completed"]
        self.assertEqual(completed.returncode, 3, completed.stdout)
        expected = (
            "Test run with 1 test passed after 0.001 seconds.\n"
            "partial line without newline\nstderr line\n"
        )
        self.assertEqual(completed.stdout, expected)
        self.assertEqual(case["log_text"], expected)

    def test_signal_death_maps_to_shell_status(self) -> None:
        completed = self._cases["signal_death"]["completed"]
        self.assertEqual(completed.returncode, 128 + signal.SIGUSR1, completed.stdout)

    def test_total_timeout_fires_on_a_chatty_command(self) -> None:
        completed = self._cases["total_timeout"]["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout[-2000:])
        self.assertEqual(completed.stdout.count("timed out after 1s"), 1)
        self.assertIn(
            "ExampleSuite timed out after 1s, while running -[Example.Tests testLoops]",
            completed.stdout,
        )

    def test_stall_fires_on_output_without_test_progress(self) -> None:
        case = self._cases["stall_fires"]
        completed = case["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout[-2000:])
        self.assertIn(
            "::error title=Hung test in CmuxTerminal::CmuxTerminal: "
            "selectionWritesRoundTripThroughSelectionPasteboard() made no progress for 1s",
            completed.stdout,
        )
        self.assertNotIn("timed out", completed.stdout)
        self.assertTrue(case["child_exited"], "stalled child survived")

    def test_stall_clock_waits_for_the_build_and_resets_on_each_event(self) -> None:
        completed = self._cases["stall_clock"]["completed"]
        self.assertEqual(completed.returncode, 0, completed.stdout)
        self.assertNotIn("made no progress", completed.stdout)

    def test_a_runner_outside_the_tree_is_sampled_first_and_left_alone(self) -> None:
        # A simulator test runner is launchd_sim's child, not the command's (cmux#59376 run 46185679058).
        case = self._cases["outside_runner"]
        completed = case["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout)
        self.assertEqual((case["calls_text"] or "").split()[0], str(case["outside_pid"]))
        self.assertTrue(case["outside_alive"], "the watchdog killed a process outside its command")

    def test_missing_sampler_is_reported_not_fatal(self) -> None:
        completed = self._cases["missing_sampler"]["completed"]
        self.assertEqual(completed.returncode, 124, completed.stdout)
        self.assertIn("Stack sampling skipped", completed.stdout)
        self.assertIn("while running stuck()", completed.stdout)

    def test_detached_descendant_holding_the_pipe_does_not_extend_the_run(self) -> None:
        completed = self._cases["detached_descendant"]["completed"]
        self.assertEqual(completed.returncode, 0, completed.stdout)

    def test_runner_cancellation_names_the_running_test(self) -> None:
        pid_file = self.temp / "child.pid"
        process = subprocess.Popen(
            [
                sys.executable, str(SCRIPT),
                "--silence-seconds", "60",
                "--label", "CmuxMobileShell",
                "--",
                *fake_test_command(f"""
                    import os, signal
                    open({str(pid_file)!r}, "w").write(str(os.getpid()))
                    print("◇ Test waitsForever() started.", flush=True)
                    signal.pause()
                """),
            ],
            cwd=ROOT,
            env=self.env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL
        )
        try:
            # Without a deadline, a watchdog that forwards nothing would block
            # this read until the job timeout.
            readable = _readable([process.stdout], 20)
            self.assertTrue(readable, "watchdog forwarded no output within 20 s")
            first = process.stdout.readline()
            self.assertIn("waitsForever() started", first)
            process.send_signal(signal.SIGTERM)
            output, _ = process.communicate(timeout=20)
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()
        self.assertEqual(process.returncode, 128 + signal.SIGTERM, output)
        self.assertIn(
            "::error title=Cancelled test in CmuxMobileShell::CmuxMobileShell was stopped by "
            "SIGTERM (job cancelled or job timeout reached), while running waitsForever()",
            output,
        )
        self.assertTrue(wait_for_exit(int(pid_file.read_text())), "child survived cancellation")

    def test_a_crashed_test_process_prints_its_open_tests_and_stack(self) -> None:
        # cmux#87912's third try: CmuxMobileLiveTests ended on signal 11 and the log held no stack.
        report = "\n".join([json.dumps({"app_name": "swiftpm-testing-helper"}), json.dumps({
            "exception": {"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"},
            "faultingThread": 1,
            "usedImages": [{"name": "CmuxMobileLiveTests"}],
            "threads": [{"frames": []}, {"queue": "com.apple.main-thread", "frames": [
                {"imageIndex": 0, "symbol": "Wire.answers(_:)", "sourceFile": "/x/Wire.swift", "sourceLine": 52},
                {"imageIndex": 0, "imageOffset": 4096}]}],
        })])
        command = textwrap.dedent("""
            import pathlib, sys
            print("\u25c7 Test opens() started.", flush=True)
            print("error: Process 'swiftpm-testing-helper' exited with unexpected signal code 11", flush=True)
            folder = pathlib.Path.home() / "Library/Logs/DiagnosticReports"
            folder.mkdir(parents=True)
            (folder / "swiftpm-testing-helper-1.ips").write_text(sys.argv[1])
            sys.exit(1)
        """)
        with tempfile.TemporaryDirectory() as home:
            done = subprocess.run(
                [sys.executable, str(SCRIPT), "--stall-seconds", "60", "--label", "kit", "--",
                 sys.executable, "-c", command, report],
                env={**os.environ, "HOME": home}, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("opens()  (started", done.stdout)
        self.assertIn("Thread 1 crashed (com.apple.main-thread):", done.stdout)
        self.assertIn("Wire.answers(_:) (Wire.swift:52)", done.stdout)
        self.assertIn("ended on signal 11", done.stdout)

    def test_requires_a_bound(self) -> None:
        completed = self.watchdog(command=["true"])
        self.assertEqual(completed.returncode, 2)
        self.assertIn(
            "set --silence-seconds, --stall-seconds, or --timeout-seconds", completed.stderr
        )


if __name__ == "__main__":
    unittest.main()
