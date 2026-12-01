"""One harness for every server class's speed: single-thread compile, 8-core cold/warm, full machine, bandwidth.

Leo, 2026-11-29: "what do we know the speeds of the various servers are?" Run once per class with
--arg worker=NAME (a Mac, owned-hetzner-1, an fss-* Freestyle VM, a Linux pool VM); --arg os=linux for Linux.
"""
from __future__ import annotations

import re
import statistics
from pathlib import Path

from benchlib.bench import Bench, BenchError

LINE = re.compile(r"FLEET-SPEED unit=(\S+) run=\d+ (?:jobs|procs)=\d+ (?:wall_s=([\d.]+)|gbps=([\d.]+))")
MACHINE = re.compile(r"FLEET-SPEED-MACHINE host=(\S+) .*?chip=\"([^\"]*)\" ncpu=(\d+)")


class FleetSpeed(Bench):
    name = "fleet-speed"
    summary = "per-class speed: st compile, 8-core cold/warm, all-core cold, memory bandwidth"
    units = "s, GB/s"
    owner = "fleet placement"
    harness = "scripts/measure/fleet-speed.sh"
    version = "1"

    def run(self, ctx) -> None:
        if not ctx.arg("worker"):
            raise BenchError("fleet-speed needs --arg worker=NAME (one class per run)")
        args = [f"runs={ctx.arg('runs') or 3}"] + ([f"units={ctx.arg('units')}"] if ctx.arg("units") else [])
        result = ctx.fleet_step(self.harness, args, ".build/artifacts/fleet-speed.txt", labels=(),
                                timeout=7200)
        if result.exit_code:
            raise BenchError(f"fleet-speed failed on fleet job {result.job_id}: {result.log_path}")
        self.ingest(ctx, result.log_path, worker=result.worker)

    def ingest(self, ctx, path, *, worker: str | None = None) -> None:
        text = Path(path).read_text(encoding="utf-8", errors="replace")
        machine = MACHINE.search(text)
        if not machine:
            raise BenchError(f"{path}: no FLEET-SPEED-MACHINE line")
        ctx.host.update({"role": "fleet", "name": worker or machine.group(1)})
        ctx.notes.append(f"{machine.group(2)}, {machine.group(3)} cpus")
        samples: dict[str, list[float]] = {}
        for m in LINE.finditer(text):
            samples.setdefault(m.group(1), []).append(float(m.group(2) or m.group(3)))
        if not samples:
            raise BenchError(f"{path}: no FLEET-SPEED rows")
        for unit, values in samples.items():
            bw = unit.startswith("membw")
            ctx.row(unit, statistics.median(values), "GB/s" if bw else "s", better="higher" if bw else "lower",
                    samples=values, n=len(values), labels={"chip": machine.group(2), "ncpu": int(machine.group(3))})


BENCH = FleetSpeed()
