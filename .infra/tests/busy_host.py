"""Wall-clock bounds that a busy or frozen CI host cannot trip.

Leo, 2026-12-04: "fix every single class of problem". The class: a test bounds wall time (`elapsed < N`, a
subprocess hang guard) on a shared runner, and the host, not the code, decides. cmux#83455's `pr pipeline / linux`
(run 49337719580, OVH 4-core runner, its test files 2-4x their base times) failed twice on tests whose code was
fine: a 2 s pool deadline read 59.4 s against its 20 s bound (test_run_checks_concurrently.py), and a step with
nothing to wait on hit its 60 s hang guard (test_ci_cmux_next_compile_status.py). Both green on the base beside it.

A ticker thread runs through the measured span. Every gap past SLACK between its ticks is time this process could
not run (the host's CPUs taken, the VM paused, memory paging); it is charged as `stalled` and taken off the elapsed
time. The bound keeps its place between the two outcomes it tells apart (the deadline, and the wait without it): a
deadline that does not stop a command still runs past it with the ticker on time. hq docs/handbook/timing-on-a-busy-host.md
fix 3 (StallWatch). Detector: tests/test_busy_host.py (a real SIGSTOP of this process is charged).
"""

from __future__ import annotations

import os
import signal
import subprocess
import threading
import time

TICK = 0.05
# A tick this late or later counts its lateness past TICK as stalled; shorter jitter is the scheduler's own.
SLACK = 0.25
# A hang guard never waits longer than this many times its bound of running time, however stalled the host.
STALL_CAP = 10
# After a hang guard's kill, how long the output may take to drain.
DRAIN = 5


class StallWatch:
    """with StallWatch() as watch: ...; watch.running() is the elapsed wall time less the stalled time."""

    def __init__(self) -> None:
        self.started = self.ended = self._last = 0.0
        self.stalled = 0.0
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def __enter__(self) -> "StallWatch":
        self.started = self._last = time.monotonic()
        self.ended = 0.0
        self._stop.clear()
        self._thread = threading.Thread(target=self._tick, name="stall-watch", daemon=True)
        self._thread.start()
        return self

    def __exit__(self, *exc) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join()
        self.ended = time.monotonic()

    def _tick(self) -> None:
        while not self._stop.wait(TICK):
            now = time.monotonic()
            with self._lock:
                gap = now - self._last
                if gap > SLACK:
                    self.stalled += gap - TICK
                self._last = now

    def _stalled_now(self, now: float) -> float:
        # A stall still open (the ticker not yet back after it): the main thread may read before the ticker does.
        gap = now - self._last
        return self.stalled + (gap - TICK if gap > SLACK and not self.ended else 0.0)

    def elapsed(self) -> float:
        return (self.ended or time.monotonic()) - self.started

    def running(self) -> float:
        with self._lock:
            now = self.ended or time.monotonic()
            return max(0.0, (now - self.started) - self._stalled_now(now))


def run(args, *, hang_guard: float, input=None, **kwargs) -> subprocess.CompletedProcess:
    """subprocess.run with a hang guard of `hang_guard` seconds of running time, not wall time: a host that stalls
    the test for a minute does not read as the command hanging. Past STALL_CAP times the bound in wall time it
    gives up anyway. Raises subprocess.TimeoutExpired as subprocess.run's timeout does."""
    if "timeout" in kwargs:
        raise TypeError("busy_host.run takes hang_guard, not timeout")
    if input is not None:
        kwargs["stdin"] = subprocess.PIPE
    capture = kwargs.pop("capture_output", False)
    if capture:
        kwargs["stdout"] = kwargs["stderr"] = subprocess.PIPE
    # Its own process group, so a hang's kill reaches what it started (the pool's `sleep 40`), not just `bash`: a
    # grandchild left alive holds the pipes open and the drain after the kill would wait on it (cmux-infra#8302 F1).
    kwargs.setdefault("start_new_session", True)
    with StallWatch() as watch, subprocess.Popen(args, **kwargs) as process:
        pending = input
        while True:
            try:
                stdout, stderr = process.communicate(pending, timeout=TICK * 4)
                break
            except subprocess.TimeoutExpired:
                pending = None
                if watch.running() > hang_guard or watch.elapsed() > hang_guard * STALL_CAP:
                    _kill_group(process)
                    try:
                        stdout, stderr = process.communicate(timeout=DRAIN)
                    except subprocess.TimeoutExpired:
                        stdout = stderr = None  # something outside the group holds the pipes: give up on the output
                    raise subprocess.TimeoutExpired(args, hang_guard, output=stdout, stderr=stderr) from None
        return subprocess.CompletedProcess(args, process.returncode, stdout, stderr)


def _kill_group(process: subprocess.Popen) -> None:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        process.kill()
