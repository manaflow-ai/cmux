# SPDX-License-Identifier: MIT
"""Whole-machine Linux counters for trials on dedicated eval machines."""
from __future__ import annotations

import os
import threading
import time
from pathlib import Path


def read_linux(proc: Path = Path("/proc")) -> tuple[float, int]:
    # The first eight fields exclude guest/guest_nice, already included in user/nice.
    with (proc / "stat").open() as f:
        cpu = f.readline().split()
    if cpu[0] != "cpu" or len(cpu) < 9:
        raise ValueError("missing aggregate CPU counters")
    ticks = [int(x) for x in cpu[1:9]]
    busy = sum(ticks[i] for i in (0, 1, 2, 5, 6)) / os.sysconf("SC_CLK_TCK")
    with (proc / "meminfo").open() as f:
        fields = {line.split(":", 1)[0]: line.split(":", 1)[1].split()
                  for line in f if ":" in line}
    total, available = fields["MemTotal"], fields["MemAvailable"]
    if total[1:] != ["kB"] or available[1:] != ["kB"]:
        raise ValueError("unexpected memory units")
    used = (int(total[0]) - int(available[0])) * 1024
    if used < 0:
        raise ValueError("invalid memory counters")
    return busy, used


class HostResources:
    """Sample system-wide used memory; bracket agent execution with CPU readings.

    Includes the agent, daemon, fixture, OS and sampler itself. This is not
    process RSS or engine-only CPU. Missing observations are explicit.
    """

    def __init__(self, reader=read_linux, interval: float = 0.25):
        self.reader = reader
        self.interval = interval
        self.samples: list[tuple[float, int]] = []
        self.errors = 0
        self.halt = threading.Event()
        self.worker: threading.Thread | None = None
        self.started = 0.0

    def _read(self) -> tuple[float, int] | None:
        try:
            return self.reader()
        except (OSError, ValueError, KeyError, IndexError):
            self.errors += 1
            return None

    def _sample(self) -> None:
        sample = self._read()
        if sample is not None:
            self.samples.append(sample)

    def _loop(self) -> None:
        while not self.halt.wait(self.interval):
            self._sample()

    def start(self) -> None:
        self.started = time.monotonic()
        self.initial = self._read()
        if self.initial is not None:
            self.samples.append(self.initial)
            self.worker = threading.Thread(target=self._loop, daemon=True)
            self.worker.start()

    def stop(self) -> dict:
        self.halt.set()
        if self.worker is not None:
            self.worker.join()
        final = self._read()
        if final is not None:
            self.samples.append(final)
        initial = self.initial
        cpu = final[0] - initial[0] if initial is not None and final is not None else None
        if cpu is not None and cpu < 0:
            cpu = None  # counter reset, never report negative CPU consumption
        # With a missing initial sample there is no observed baseline for the peak delta.
        peak = max((s[1] for s in self.samples), default=None)
        return {
            "scope": "linux-whole-machine",
            "duration_s": round(time.monotonic() - self.started, 3),
            "sample_interval_s": self.interval,
            "samples": len(self.samples),
            "read_errors": self.errors,
            "busy_cpu_s": round(cpu, 3) if cpu is not None else None,
            "initial_used_bytes": initial[1] if initial is not None else None,
            "sampled_peak_used_bytes": peak,
            "sampled_peak_delta_bytes": peak - initial[1] if initial is not None and peak is not None else None,
        }
