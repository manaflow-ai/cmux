#!/usr/bin/env python3
"""Behavioral guard for the CI xcodebuild prompt wrapper."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import re
import json
import signal
import subprocess
import sys
import textwrap
import os
import tempfile
import time
import importlib.util
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts" / "ci" / "xcodebuild_noninteractive.py"
# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", ROOT / "tests" / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)
PROMPT = "Press space to interact, D to debug, or any other key to quit"
# xcodebuild prints this and relaunches the crashed app host, resuming the run.
# Same string as RESTART_MARKER in scripts/ci/app_host_result_accounting.py.
RESTART = (
    "Restarting after unexpected exit, crash, or test timeout; "
    "summary will include totals from previous launches."
)
RESTART_BUDGET_EXIT_CODE = 123
STARTUP_HANG_EXIT_CODE = 122


def _wait_for_exit(pid: int, seconds: float = 5.0) -> bool:
    return process_gone.died(pid, within=seconds)


def test_startup_deadline() -> None:
    """A runner that never connects ends at the startup deadline, not xcodebuild's ~700s."""
    env = dict(os.environ, CMUX_XCODEBUILD_NONINTERACTIVE_STARTUP_TIMEOUT_SECONDS="0.5")  # short knob: the startup deadline under test: the fake runner never connects, so its firing is the behaviour
    # App-host log noise after "Testing started" must not count as a connected runner.
    hung = (
        "import time;print('Testing started',flush=True);"
        "print('2026-09-25 15:57:32.533062-0700 cmux DEV[1:2] [Connection] noise',flush=True);"
        "time.sleep(30)"
    )
    # Once a suite starts, a slow test is the idle timeout's business, not this one.
    connected = (
        "import time;print('Testing started',flush=True);"
        "print(\"Test Suite 'Selected tests' started at 2026-09-25\",flush=True);"
        "time.sleep(1.2);print('done',flush=True)"
    )
    with ThreadPoolExecutor(max_workers=2) as pool:
        hung_res, conn_res = pool.map(
            lambda code: subprocess.run([sys.executable, str(HELPER), sys.executable, "-c", code],
                                        env=env, capture_output=True, text=True, timeout=12, stdin=subprocess.DEVNULL),
            (hung, connected),
        )
    assert hung_res.returncode == STARTUP_HANG_EXIT_CODE, (hung_res.returncode, hung_res.stderr)
    assert "Startup hang: no test started within 0.5s" in hung_res.stderr, hung_res.stderr
    assert conn_res.returncode == 0, (conn_res.returncode, conn_res.stderr)


def test_sigterm_cleans_up_detached_test_descendant() -> None:
    """Cancellation must stop app-host descendants outside xcodebuild's group."""
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        record = root / "tree.json"
        child = root / "fake_xcodebuild.py"
        child.write_text(
            textwrap.dedent(
                f"""
                import json, os, signal, subprocess, sys, time
                helper = subprocess.Popen(
                    [sys.executable, "-c", "import pathlib,signal; signal.signal(signal.SIGTERM,signal.SIG_IGN); pathlib.Path({str(record) + '.ready'!r}).touch(); signal.pause()"],
                    start_new_session=True,
                )
                while not os.path.exists({str(record) + '.ready'!r}): time.sleep(0.01)
                with open({str(record)!r} + ".tmp", "w") as handle:
                    json.dump({{"helper": helper.pid}}, handle)
                os.rename({str(record)!r} + ".tmp", {str(record)!r})
                signal.pause()
                """
            ),
            encoding="utf-8",
        )
        wrapper = subprocess.Popen(
            [sys.executable, str(HELPER), sys.executable, str(child)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL
        )
        helper = None
        try:
            deadline = time.monotonic() + 5
            while not record.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            assert record.exists(), "fake xcodebuild did not start"
            helper = int(json.loads(record.read_text())["helper"])
            os.kill(wrapper.pid, signal.SIGTERM)
            assert wrapper.wait(timeout=10) == 124
            assert _wait_for_exit(helper), "SIGTERM orphaned the detached test helper"
        finally:
            if wrapper.poll() is None:
                wrapper.kill()
                wrapper.wait()
            if helper is not None and process_gone.running(helper):
                os.kill(helper, signal.SIGKILL)


def test_compiler_timeout_evidence() -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        child_pid = root / "child-pid"
        calls = root / "sample-calls"
        ps = root / "ps"
        ps.write_text("#!/usr/bin/env python3\nimport os, pathlib, time\n"
                      "if os.environ.get('STALL_PS'): time.sleep(20)\n"
                      "pid = int(pathlib.Path(os.environ['TEST_CHILD_PID_FILE']).read_text())\n"
                      "print(f'{pid} 1 0:02.00 00:12 S /Applications/Xcode.app/xcodebuild')\n"
                      "print(f'{pid+1000000} {pid} 0:08.12 00:10 R /Applications/Xcode.app/swift-frontend')\n"
                      "print('999999 1 0:20.00 00:20 R /private-secret/swift-frontend')\n")
        ps.chmod(0o755)
        sample = root / "sample"
        sample.write_text("#!/usr/bin/env python3\nimport os, pathlib, sys, time\n"
                          "if os.environ.get('STALL_SAMPLE'): time.sleep(20)\n"
                          "pathlib.Path(os.environ['TEST_SAMPLE_CALLS']).write_text(' '.join(sys.argv[1:]))\n"
                          "print('Command line: DO_NOT_PRINT_SECRET\\nCall graph:\\ncompiler stack fixture\\nBinary Images:\\nprivate metadata')\n")
        sample.chmod(0o755)
        child = "import os,time,pathlib;pathlib.Path(os.environ['TEST_CHILD_PID_FILE']).write_text(str(os.getpid()));print('SwiftCompile ContentView.swift',flush=True);time.sleep(60)"
        env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'],
                   TEST_CHILD_PID_FILE=str(child_pid), TEST_SAMPLE_CALLS=str(calls),
                   CMUX_XCODEBUILD_NONINTERACTIVE_IDLE_TIMEOUT_SECONDS="0.15",  # short knob: the idle deadline under test: the child sleeps 60 s after one line, so its firing is the behaviour
                   CMUX_XCODEBUILD_NONINTERACTIVE_LOG_PATH=str(root / "timeout.log"))
        result = subprocess.run([sys.executable, str(HELPER), sys.executable, "-c", child],
                                env=env, capture_output=True, text=True, timeout=12, stdin=subprocess.DEVNULL)
        assert result.returncode == 124, result.stderr
        assert "[idle timeout] compiler process snapshot" in result.stdout, result.stdout
        assert "swift-frontend" in result.stdout and "0:08.12" in result.stdout
        assert "pid=999999 " not in result.stdout
        assert "DO_NOT_PRINT_SECRET" not in result.stdout and "private metadata" not in result.stdout
        assert result.stdout.count("compiler process snapshot") == 2
        assert "compiler stack fixture" in (root / "timeout.log").read_text()
        assert "compiler stack fixture" in result.stdout
        assert calls.read_text().split()[0] == str(int(child_pid.read_text()) + 1000000)

        def run_stalled(stalled_tool: str):
            sub_pid = root / f"child-pid-{stalled_tool}"
            sub_calls = root / f"sample-calls-{stalled_tool}"
            sub_log = root / f"timeout-{stalled_tool}.log"
            return stalled_tool, subprocess.run(
                [sys.executable, str(HELPER), sys.executable, "-c", child],
                env={**env, stalled_tool: "1", "TEST_CHILD_PID_FILE": str(sub_pid),
                     "TEST_SAMPLE_CALLS": str(sub_calls),
                     "CMUX_XCODEBUILD_NONINTERACTIVE_LOG_PATH": str(sub_log)},
                capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL,
            )

        with ThreadPoolExecutor(max_workers=2) as pool:
            for stalled_tool, res in pool.map(run_stalled, ("STALL_PS", "STALL_SAMPLE")):
                assert res.returncode == 124, (stalled_tool, res.stderr)


def main() -> int:
    def _run(code: str, *, env: dict[str, str] | None = None, timeout: float = 30) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(HELPER), sys.executable, "-c", code],
            cwd=ROOT,
            text=True,
            capture_output=True,
            check=False,
            timeout=timeout,
            env=env,
            stdin=subprocess.DEVNULL,
        )

    child = textwrap.dedent(
        f"""
        import sys
        import termios
        import tty

        prompt = {PROMPT!r}
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        try:
            for _ in range(2):
                print(prompt, flush=True)
                ch = sys.stdin.read(1)
                print('received=' + ch, flush=True)
                termios.tcflush(fd, termios.TCIFLUSH)
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        raise SystemExit(7)
        """
    )

    timeout_child = textwrap.dedent(
        """
        import time

        print("ready", flush=True)
        time.sleep(10)
        """
    )
    timeout_env = {
        **os.environ,
        "CMUX_XCODEBUILD_NONINTERACTIVE_IDLE_TIMEOUT_SECONDS": "0.2",  # short knob: the idle deadline under test against a fake child that goes quiet; the test wants exit 124
    }

    # App-host log lines (NSLog-style prefix) are background noise: a stalled
    # test host that keeps polling must still idle-time out.
    noisy_idle_child = textwrap.dedent(
        """
        import time

        print("ready", flush=True)
        for _ in range(60):
            print("2026-09-08 14:03:49.521479+0000 cmux DEV[13904:67193] [CloudVM] GET /api/vm not_signed_in 1ms", flush=True)
            time.sleep(0.05)
        """
    )
    noisy_idle_env = {
        **os.environ,
        "CMUX_XCODEBUILD_NONINTERACTIVE_IDLE_TIMEOUT_SECONDS": "0.5",  # short knob: the idle deadline under test: noise without test progress must still end at it (exit 124)
    }

    # Real test progress interleaved with the same noise keeps the run alive.
    progressing_child = textwrap.dedent(
        """
        import time

        for index in range(6):
            print("2026-09-08 14:03:49.521479+0000 cmux DEV[13904:67193] [generic_renderer] tick", flush=True)
            print(f"\u25c7 Test example{index}() started.", flush=True)
            time.sleep(0.25)
        print("done", flush=True)
        raise SystemExit(3)
        """
    )
    # A generous idle window relative to the child's cadence: this asserts the
    # reset, not scheduling latency on a loaded machine.
    progressing_env = {
        **os.environ,
        "CMUX_XCODEBUILD_NONINTERACTIVE_IDLE_TIMEOUT_SECONDS": "3",
    }

    # A crash-looping app host restarts and resumes forever. Every restart
    # already makes the run non-ratchetable (run_is_complete in
    # scripts/ci/app_host_result_accounting.py), so once the budget is spent
    # the helper must abort instead of holding a macOS concurrency slot to the
    # job timeout. https://github.com/manaflow-ai/cmux/issues/13707
    crash_loop_child = textwrap.dedent(
        f"""
        import time

        for _ in range(8):
            print("Test Case '-[cmuxTests.FooTests testOne]' started.", flush=True)
            print({RESTART!r}, flush=True)
            time.sleep(0.05)
        time.sleep(600)
        """
    )
    crash_loop_env = {
        **os.environ,
        "CMUX_XCODEBUILD_NONINTERACTIVE_RESTART_BUDGET": "2",
    }

    # A shard that spends its restart headroom and still finishes keeps its own
    # verdict. Padding straddles the helper's 4096-byte reads so a marker split
    # across two reads is counted once, and never twice.
    within_budget_child = textwrap.dedent(
        f"""
        for _ in range(2):
            print("x" * 5000, flush=True)
            print({RESTART!r}, flush=True)
        print("** TEST SUCCEEDED **", flush=True)
        """
    )

    # A slow-but-healthy shard never restarts, so the budget must not bound it.
    slow_healthy_child = textwrap.dedent(
        """
        import time

        for index in range(6):
            print(f"◇ Test example{index}() started.", flush=True)
            time.sleep(0.25)
        print("** TEST SUCCEEDED **", flush=True)
        """
    )

    post_test_env = {
        **os.environ,
        "CMUX_XCODEBUILD_NONINTERACTIVE_POST_TEST_TIMEOUT_SECONDS": "0.2",  # short knob: the post-test deadline under test against a fake child; no real xcodebuild runs
    }
    passing_post_test_child = textwrap.dedent(
        """
        import time

        print("Test Suite 'Selected tests' passed at now", flush=True)
        print("\\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds", flush=True)
        time.sleep(10)
        """
    )
    failing_post_test_child = textwrap.dedent(
        """
        import time

        print("Test Suite 'Selected tests' failed at now", flush=True)
        print("\\t Executed 1 test, with 1 failure (1 unexpected) in 0.001 seconds", flush=True)
        time.sleep(10)
        """
    )
    mixed_framework_child = textwrap.dedent(
        """
        import time

        print("Test Suite 'Selected tests' passed at now", flush=True)
        print("\\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds", flush=True)
        print("Test run started.", flush=True)
        time.sleep(0.35)
        print("Test run with 1 test in 1 suite passed after 0.350 seconds.", flush=True)
        time.sleep(10)
        """
    )
    failing_mixed_framework_child = textwrap.dedent(
        """
        import time

        print("Test Suite 'Selected tests' passed at now", flush=True)
        print("\\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds", flush=True)
        print("Test run started.", flush=True)
        time.sleep(0.35)
        print("Test run with 1 test in 1 suite failed after 0.350 seconds.", flush=True)
        time.sleep(10)
        """
    )
    direct_output_child = "import sys; sys.stdout.write('x' * 262144); sys.stdout.flush()"

    def _run_sigterm():
        # An outer timeout terminates the wrapper; the wrapped process group must
        # go with it instead of surviving to hold the batch's output pipe open.
        with tempfile.TemporaryDirectory() as sigterm_dir:
            pid_file = Path(sigterm_dir) / "child.pid"
            sigterm_child = textwrap.dedent(
                f"""
                import os
                import time

                open({str(pid_file)!r}, "w").write(str(os.getpid()))
                print("ready", flush=True)
                time.sleep(30)
                """
            )
            wrapper = subprocess.Popen(
                [sys.executable, str(HELPER), sys.executable, "-c", sigterm_child],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                stdin=subprocess.DEVNULL,
            )
            deadline = time.monotonic() + 10
            while not pid_file.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            wrapper.send_signal(15)
            try:
                wrapper_stdout, wrapper_stderr = wrapper.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                wrapper.kill()
                return ("timeout", None, "", "", None)
            child_pid = int(pid_file.read_text())
            died = process_gone.died(child_pid, within=6)
            if not died:
                os.kill(child_pid, 9)
            return ("ok", wrapper.returncode, wrapper_stdout, wrapper_stderr, died)

    def _run_finalizing():
        # xcodebuild's own verdict line means it is writing the result bundle;
        # the post-test deadline restarts once there instead of cutting the write.
        with tempfile.TemporaryDirectory() as finalize_dir:
            finalized = Path(finalize_dir) / "Info.plist"
            finalizing_child = textwrap.dedent(
                f"""
                import time
                from pathlib import Path

                print("Test Suite 'Selected tests' passed at now", flush=True)
                time.sleep(1.4)
                print("** TEST EXECUTE SUCCEEDED **", flush=True)
                time.sleep(1.4)
                Path({str(finalized)!r}).write_text("finalized")
                """
            )
            res = _run(
                finalizing_child,
                timeout=15,
                env={
                    **os.environ,
                    "CMUX_XCODEBUILD_NONINTERACTIVE_POST_TEST_TIMEOUT_SECONDS": "2",
                },
            )
            return res, finalized.exists()

    def _run_log():
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "helper.log"
            res = _run(
                "print('child-log-line', flush=True)",
                env={**os.environ, "CMUX_XCODEBUILD_NONINTERACTIVE_LOG_PATH": str(log_path)},
            )
            return res, log_path.read_text() if log_path.exists() else ""

    def _run_crash_loop():
        try:
            return ("ok", _run(crash_loop_child, env=crash_loop_env, timeout=30))
        except subprocess.TimeoutExpired:
            return ("timeout", None)

    workers = min(8, max(4, os.cpu_count() or 4))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        f_prompt = pool.submit(_run, child)
        f_timeout = pool.submit(_run, timeout_child, env=timeout_env, timeout=5)
        f_noisy_idle = pool.submit(_run, noisy_idle_child, env=noisy_idle_env, timeout=10)
        f_progressing = pool.submit(_run, progressing_child, env=progressing_env, timeout=20)
        f_crash_loop = pool.submit(_run_crash_loop)
        f_within_budget = pool.submit(_run, within_budget_child, env=crash_loop_env, timeout=30)
        f_slow_healthy = pool.submit(_run, slow_healthy_child, env=crash_loop_env, timeout=30)
        f_sigterm = pool.submit(_run_sigterm)
        f_heartbeat = pool.submit(
            _run,
            "import os, time; os.close(1); os.close(2); time.sleep(0.35)",
            env={**os.environ, "CMUX_XCODEBUILD_NONINTERACTIVE_HEARTBEAT_SECONDS": "0.1"},
            timeout=5,
        )
        f_passing_post = pool.submit(_run, passing_post_test_child, env=post_test_env, timeout=5)
        f_failing_post = pool.submit(_run, failing_post_test_child, env=post_test_env, timeout=5)
        f_finalizing = pool.submit(_run_finalizing)
        f_mixed = pool.submit(_run, mixed_framework_child, env=post_test_env, timeout=5)
        f_failing_mixed = pool.submit(_run, failing_mixed_framework_child, env=post_test_env, timeout=5)
        f_direct = pool.submit(_run, direct_output_child, timeout=5)
        f_log = pool.submit(_run_log)

    result = f_prompt.result()
    if result.returncode != 7:
        print(result.stdout, end="")
        print(result.stderr, end="", file=sys.stderr)
        print(f"FAIL: expected wrapped command exit 7, got {result.returncode}")
        return 1
    if result.stdout.count("received=q") != 2:
        print(result.stdout, end="")
        print("FAIL: helper did not answer each crash prompt with q")
        return 1

    timeout_result = f_timeout.result()
    if timeout_result.returncode != 124:
        print(timeout_result.stdout, end="")
        print(timeout_result.stderr, end="", file=sys.stderr)
        print(f"FAIL: expected timeout exit 124, got {timeout_result.returncode}")
        return 1
    if "Idle timed out after 0.2s" not in timeout_result.stderr:
        print(timeout_result.stdout, end="")
        print(timeout_result.stderr, end="", file=sys.stderr)
        print("FAIL: helper did not report idle timeout")
        return 1

    noisy_idle_result = f_noisy_idle.result()
    if noisy_idle_result.returncode != 124 or "no test progress" not in noisy_idle_result.stderr:
        print(noisy_idle_result.stdout, end="")
        print(noisy_idle_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: app-host log noise kept the idle timeout from firing "
            f"(exit {noisy_idle_result.returncode})"
        )
        return 1

    progressing_result = f_progressing.result()
    if progressing_result.returncode != 3:
        print(progressing_result.stdout, end="")
        print(progressing_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: test progress should reset the idle timeout "
            f"(expected exit 3, got {progressing_result.returncode})"
        )
        return 1

    crash_loop_state, crash_loop_result = f_crash_loop.result()
    if crash_loop_state == "timeout":
        print(
            "FAIL: the helper resumed a restarting app host instead of "
            "aborting it once the restart budget was spent"
        )
        return 1
    if crash_loop_result.returncode != RESTART_BUDGET_EXIT_CODE:
        print(crash_loop_result.stdout, end="")
        print(crash_loop_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: expected app-host restart budget abort exit "
            f"{RESTART_BUDGET_EXIT_CODE}, got {crash_loop_result.returncode}"
        )
        return 1
    if "app-host restart budget" not in crash_loop_result.stderr:
        print(crash_loop_result.stdout, end="")
        print(crash_loop_result.stderr, end="", file=sys.stderr)
        print("FAIL: restart-budget abort did not name itself in stderr")
        return 1
    observed = re.search(r"restarted the app host (\d+) times \(budget 2\)", crash_loop_result.stderr)
    if observed is None or int(observed.group(1)) < 3:
        print(crash_loop_result.stdout, end="")
        print(crash_loop_result.stderr, end="", file=sys.stderr)
        print("FAIL: restart-budget abort did not report the observed restart count")
        return 1

    within_budget_result = f_within_budget.result()
    if within_budget_result.returncode != 0:
        print(within_budget_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: two restarts are within a budget of 2 and must not abort "
            f"(got exit {within_budget_result.returncode})"
        )
        return 1

    slow_healthy_result = f_slow_healthy.result()
    if slow_healthy_result.returncode != 0:
        print(slow_healthy_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: a shard that never restarts must not hit the restart budget "
            f"(got exit {slow_healthy_result.returncode})"
        )
        return 1

    sig_state, sig_rc, wrapper_stdout, wrapper_stderr, child_died = f_sigterm.result()
    if sig_state == "timeout":
        print("FAIL: helper did not exit after SIGTERM")
        return 1
    if sig_rc != 124 or "Terminated by signal 15" not in wrapper_stdout:
        print(wrapper_stdout, end="")
        print(wrapper_stderr, end="", file=sys.stderr)
        print(f"FAIL: expected SIGTERM to exit 124, got {sig_rc}")
        return 1
    if not child_died:
        print("FAIL: wrapped child survived the helper's SIGTERM")
        return 1

    heartbeat_result = f_heartbeat.result()
    if heartbeat_result.returncode != 0 or heartbeat_result.stdout.count(
        "[xcodebuild still running after"
    ) < 2:
        print(heartbeat_result.stdout, end="")
        print(heartbeat_result.stderr, end="", file=sys.stderr)
        print("FAIL: helper did not emit recurring heartbeats for a quiet child")
        return 1

    passing_post_test_result = f_passing_post.result()
    if passing_post_test_result.returncode != 0:
        print(passing_post_test_result.stdout, end="")
        print(passing_post_test_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: expected post-test timeout after passing Selected tests summary to exit 0, "
            f"got {passing_post_test_result.returncode}"
        )
        return 1

    # Run the wall-clock bounded check outside the parallel pool so scheduler jitter never affects noisy_elapsed.
    noisy_post_test_child = textwrap.dedent(
        """
        import time

        print("Test Suite 'Selected tests' passed at now", flush=True)
        print("\\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds", flush=True)
        for _ in range(20):
            print("post-summary-noise", flush=True)
            time.sleep(0.1)
        """
    )
    noisy_started = time.monotonic()
    noisy_post_test_result = _run(noisy_post_test_child, env=post_test_env, timeout=5)
    noisy_elapsed = time.monotonic() - noisy_started
    if noisy_post_test_result.returncode != 0:
        print(noisy_post_test_result.stdout, end="")
        print(noisy_post_test_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: expected noisy post-test timeout after passing Selected tests summary "
            f"to exit 0, got {noisy_post_test_result.returncode}"
        )
        return 1
    if noisy_elapsed > 1.5:
        print(noisy_post_test_result.stdout, end="")
        print(noisy_post_test_result.stderr, end="", file=sys.stderr)
        print(f"FAIL: noisy post-test timeout was rearmed; elapsed {noisy_elapsed:.2f}s")
        return 1

    failing_post_test_result = f_failing_post.result()
    if failing_post_test_result.returncode != 125:
        print(failing_post_test_result.stdout, end="")
        print(failing_post_test_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: expected post-test timeout after failed Selected tests summary to exit 125, "
            f"got {failing_post_test_result.returncode}"
        )
        return 1

    finalizing_result, finalized_exists = f_finalizing.result()
    if (
        finalizing_result.returncode != 0
        or not finalized_exists
        or "printed its verdict" not in finalizing_result.stdout
    ):
        print(finalizing_result.stdout, end="")
        print(finalizing_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: post-test timeout stopped xcodebuild while it finalized the result bundle "
            f"(exit {finalizing_result.returncode})"
        )
        return 1

    mixed_framework_result = f_mixed.result()
    if mixed_framework_result.returncode != 0:
        print(mixed_framework_result.stdout, end="")
        print(mixed_framework_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: expected the completed mixed-framework run to exit 0, "
            f"got {mixed_framework_result.returncode}"
        )
        return 1
    if "Test run with 1 test in 1 suite passed" not in mixed_framework_result.stdout:
        print(mixed_framework_result.stdout, end="")
        print(mixed_framework_result.stderr, end="", file=sys.stderr)
        print("FAIL: helper killed Swift Testing after the XCTest summary")
        return 1

    failing_mixed_framework_result = f_failing_mixed.result()
    if failing_mixed_framework_result.returncode != 125:
        print(failing_mixed_framework_result.stdout, end="")
        print(failing_mixed_framework_result.stderr, end="", file=sys.stderr)
        print(
            "FAIL: expected failed Swift Testing summary to exit 125, "
            f"got {failing_mixed_framework_result.returncode}"
        )
        return 1

    direct_output_result = f_direct.result()
    if direct_output_result.returncode != 0:
        print(direct_output_result.stdout, end="")
        print(direct_output_result.stderr, end="", file=sys.stderr)
        print(f"FAIL: expected direct output child exit 0, got {direct_output_result.returncode}")
        return 1
    if direct_output_result.stdout.count("x") != 262144:
        print(direct_output_result.stderr, end="", file=sys.stderr)
        print(
            f"FAIL: direct helper output was truncated to {direct_output_result.stdout.count('x')} bytes"
        )
        return 1

    log_result, log_text = f_log.result()
    if log_result.returncode != 0:
        print(log_result.stdout, end="")
        print(log_result.stderr, end="", file=sys.stderr)
        print(f"FAIL: expected log child exit 0, got {log_result.returncode}")
        return 1
    if "child-log-line" not in log_text:
        print(log_result.stdout, end="")
        print(log_result.stderr, end="", file=sys.stderr)
        print("FAIL: helper did not write child output to log path")
        return 1

    print(
        "PASS: xcodebuild noninteractive helper dismisses crash prompts, "
        "heartbeats quiet children, idle-times out stuck children, and aborts "
        "an app-host crash loop once its restart budget is spent"
    )
    return 0


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    if not unittest.main(argv=sys.argv[:1], exit=False).result.wasSuccessful():
        sys.exit(1)
    sys.exit(main())
