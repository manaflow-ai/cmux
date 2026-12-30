# SPDX-License-Identifier: MIT
"""Measure explicitly selected owned-worker processes during a benchmark."""
from __future__ import annotations

import argparse
import json
import math
import os
import subprocess
import sys
import time
from pathlib import Path


def cpu_seconds(value):
    # ps TIME is cumulative CPU time, with optional days and fractional seconds.
    days, sep, clock = value.partition("-")
    parts = (clock if sep else days).split(":")
    if len(parts) not in (2, 3):
        raise ValueError("unexpected CPU time format")
    total = float(parts[-1]) + 60 * int(parts[-2])
    if len(parts) == 3:
        total += 3600 * int(parts[0])
    if sep:
        total += 86400 * int(days)
    if not math.isfinite(total) or total < 0:
        raise ValueError("invalid CPU time")
    return total


def parse_ps(output, pids):
    rows = {}
    for line in output.splitlines():
        # pid, five lstart fields, cumulative CPU time, RSS (KiB).
        fields = line.split()
        if len(fields) != 8:
            raise ValueError("unexpected process accounting row")
        pid = int(fields[0])
        if pid not in pids or pid in rows:
            raise ValueError("unexpected or repeated process")
        rss = int(fields[-1])
        if rss < 0:
            raise ValueError("invalid RSS")
        rows[pid] = {"start": " ".join(fields[1:6]),
                     "cpu_seconds": cpu_seconds(fields[6]), "rss_bytes": rss * 1024}
    if set(rows) != set(pids):
        raise ValueError("selected worker exited or is unavailable")
    return rows


def parse_linux_stat(text, pid, ticks_per_second, page_size):
    # The process name is parenthesized and may itself contain spaces or
    # parentheses. Fields after its final closing parenthesis are numeric
    # except for the state. Read only the selected worker's accounting fields.
    prefix, separator, tail = text.rpartition(") ")
    fields = tail.split()
    if (not separator or not prefix.startswith(f"{pid} (") or len(fields) < 22
            or fields[0] in ("Z", "X", "x")):
        raise ValueError("invalid or exited worker stat")
    user, system = int(fields[11]), int(fields[12])
    start, rss = int(fields[19]), int(fields[21])
    if min(user, system, start, rss) < 0 or ticks_per_second <= 0 or page_size <= 0:
        raise ValueError("invalid worker accounting counters")
    return {"start": f"linux:{start}", "cpu_seconds": (user + system) / ticks_per_second,
            "rss_bytes": rss * page_size}


_ORIG_SYSCONF = os.sysconf
_ORIG_PATH_READ_TEXT = Path.read_text
_LINUX_SYSCONF: tuple[int, int] | None = None


def _read_proc_stat_raw(pid: int) -> str:
    fd = os.open(f"/proc/{pid}/stat", os.O_RDONLY)
    try:
        chunks = []
        while True:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            chunks.append(chunk)
        raw = chunks[0] if len(chunks) == 1 else b"".join(chunks)
    finally:
        os.close(fd)
    return raw.decode("utf-8", errors="replace")


def read_snapshot(pids):
    global _LINUX_SYSCONF
    if sys.platform.startswith("linux"):
        if os.sysconf is _ORIG_SYSCONF and Path.read_text is _ORIG_PATH_READ_TEXT:
            if _LINUX_SYSCONF is None:
                _LINUX_SYSCONF = (os.sysconf("SC_CLK_TCK"), os.sysconf("SC_PAGE_SIZE"))
            ticks_per_second, page_size = _LINUX_SYSCONF
            return {
                pid: parse_linux_stat(_read_proc_stat_raw(pid), pid, ticks_per_second, page_size)
                for pid in pids
            }
        ticks_per_second = os.sysconf("SC_CLK_TCK")
        page_size = os.sysconf("SC_PAGE_SIZE")
        return {
            pid: parse_linux_stat(Path(f"/proc/{pid}/stat").read_text(encoding="utf-8", errors="replace"),
                                  pid, ticks_per_second, page_size)
            for pid in pids
        }
    result = subprocess.run(
        ["ps", "-p", ",".join(map(str, sorted(pids))),
         "-o", "pid=", "-o", "lstart=", "-o", "time=", "-o", "rss="],
        env={**os.environ, "LC_ALL": "C"}, capture_output=True, text=True, timeout=5,
        check=True,
    )
    return parse_ps(result.stdout, pids)


class _Accounting:
    """One-pass accounting: keep counters and peaks, never sample history."""

    def __init__(self):
        self.count = 0
        self.first_time = self.last_time = None
        self.processes = {}
        self.peak_sum = 0

    def add(self, timestamp, snapshot):
        if self.count == 0:
            self.first_time = timestamp
            self.processes = {
                pid: (p["start"], p["cpu_seconds"], p["cpu_seconds"], p["rss_bytes"])
                for pid, p in snapshot.items()
            }
        else:
            if snapshot.keys() != self.processes.keys():
                raise ValueError("worker set changed during benchmark")
            if timestamp < self.last_time:
                raise ValueError("sampling time moved backwards")
            # Validate every identity and counter before updating any peak.
            for pid, (start, _, previous, _) in self.processes.items():
                current = snapshot[pid]
                if current["start"] != start or current["cpu_seconds"] < previous:
                    raise ValueError("worker identity or CPU counter changed during benchmark")
            for pid, (start, first, _, peak) in self.processes.items():
                current = snapshot[pid]
                self.processes[pid] = (start, first, current["cpu_seconds"],
                                       max(peak, current["rss_bytes"]))
        self.last_time = timestamp
        self.count += 1
        self.peak_sum = max(self.peak_sum, sum(p["rss_bytes"] for p in snapshot.values()))

    def summary(self):
        if self.count < 2 or self.last_time <= self.first_time:
            raise ValueError("need two distinct sampling times")
        elapsed = self.last_time - self.first_time
        per_process = [
            {"pid": pid, "cpu_seconds": previous - first, "peak_sampled_rss_bytes": peak}
            for pid, (_, first, previous, peak) in sorted(self.processes.items())
        ]
        cpu = sum(p["cpu_seconds"] for p in per_process)
        return {"elapsed_seconds": elapsed, "samples": self.count, "cpu_seconds": cpu,
                "mean_cpu_percent_one_core": 100 * cpu / elapsed,
                "peak_sampled_sum_rss_bytes": self.peak_sum,
                "gpu_utilization_percent": None, "processes": per_process}


def summarize(samples):
    accounting = _Accounting()
    for timestamp, snapshot in samples:
        accounting.add(timestamp, snapshot)
    return accounting.summary()


def measure(pids, command, interval, max_seconds):
    accounting = _Accounting()
    accounting.add(time.monotonic(), read_snapshot(pids))
    started = time.monotonic()
    process = subprocess.Popen(command)
    errors = []
    timed_out = False
    try:
        while True:
            remaining = max_seconds - (time.monotonic() - started)
            if remaining <= 0:
                timed_out = True
                break
            try:
                process.wait(timeout=min(interval, remaining))
            except subprocess.TimeoutExpired:
                pass
            try:
                accounting.add(time.monotonic(), read_snapshot(pids))
            except ValueError as exc:
                errors.append(str(exc))
            except (OSError, subprocess.SubprocessError) as exc:
                errors.append(type(exc).__name__)
            if process.returncode is not None:
                break
    finally:
        if process.poll() is None:
            # Only the benchmark child we created; never the sampled workers.
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
    report = {"benchmark_exit_code": process.returncode, "timed_out": timed_out,
              "sampling_interval_seconds": interval, "accounting_valid": False,
              "sample_errors": errors, "metrics": None}
    if not errors and not timed_out:
        try:
            report["metrics"] = accounting.summary()
            report["accounting_valid"] = True
        except ValueError as exc:
            report["sample_errors"].append(str(exc))
    return report


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--owned-fixtures", action="store_true", required=True)
    parser.add_argument("--pid", type=int, action="append", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--interval", type=float, default=0.25)
    parser.add_argument("--max-seconds", type=float, default=600)
    parser.add_argument("command", nargs=argparse.REMAINDER, help="benchmark command after --")
    args = parser.parse_args(argv)
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if (not command or any(p <= 0 for p in args.pid) or len(set(args.pid)) != len(args.pid)
            or not 0.05 <= args.interval <= 5 or not 0 < args.max_seconds <= 3600):
        parser.error("require distinct positive worker PIDs, a command, and bounded sampling times")
    try:
        report = measure(set(args.pid), command, args.interval, args.max_seconds)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        report = {"accounting_valid": False, "metrics": None, "sample_errors": [type(exc).__name__],
                  "benchmark_exit_code": None}
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return int(not report["accounting_valid"] or report["benchmark_exit_code"] != 0)


if __name__ == "__main__":
    raise SystemExit(main())
