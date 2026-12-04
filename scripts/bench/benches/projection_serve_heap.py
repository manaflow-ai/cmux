"""projection-serve-heap: what a projected folder's server (`cmux-tui link project serve`, one per projected Cloud
chat) holds on the Mac, at its peak while it lists the folder and for the rest of its life (cmux#74045).

Harness: scripts/measure/projection-serve-heap.sh on a fleet Mac. It builds cmux-tui at each commit, serves a
generated folder of N files to a stand-in machine that takes the manifests and reads nothing, and prints one line
per arm:

  PROJHEAP {"arm": "before" | "after", "sha", "files", "entries", "peak_mb", "held_mb", "full_ms"}

Rows (labels: arm, files), better = lower: peak (MB, phys_footprint_peak), held (MB, phys_footprint once serving).
Both arms run on one host in one step, so the pair compares itself.

Run: `cmux-bench projection-serve-heap [--arg files=500000] [--arg base=SHA]`; `--import LOG` reads a run's log.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context

LINE = re.compile(r"PROJHEAP (\{.*\})\s*$")
HOST = re.compile(r"PROJHEAP-HOST (\S+) (\S+) (\S+)")


class ProjectionServeHeap(Bench):
    name = "projection-serve-heap"
    summary = "a projected folder's server on the Mac: peak and held memory (MB) at N files, before and after"
    units = "MB"
    owner = "projected folders (RFD 0007)"
    hosts = ("fleet",)
    harness = "scripts/measure/projection-serve-heap.sh"
    version = "1"
    self_normalizing = True  # both arms on one host in one step

    def run(self, ctx: Context) -> None:
        args = [f"files={ctx.arg('files') or 500000}"]
        args += [f"{key}={ctx.arg(key)}" for key in ("base", "head") if ctx.arg(key)]
        result = ctx.fleet_step(self.harness, args, None, step_class="light", labels=(), measurement=False,
                                timeout=5400)
        if result.exit_code:
            raise BenchError(f"projection-serve-heap failed on fleet job {result.job_id}: {result.log_path}")
        self.ingest(ctx, result.log_path, worker=result.worker)

    def ingest(self, ctx: Context, path: Path, *, worker: str | None = None) -> None:
        text = Path(path).read_text(encoding="utf-8", errors="replace")
        found = 0
        for raw in text.splitlines():
            m = LINE.search(raw)
            if not m:
                continue
            try:
                row = json.loads(m.group(1))
            except json.JSONDecodeError:
                continue
            found += 1
            labels = {"arm": str(row.get("arm")), "files": str(row.get("files"))}
            ctx.row("peak", float(row["peak_mb"]), "MB", better="lower", labels=labels)
            ctx.row("held", float(row["held_mb"]), "MB", better="lower", labels=labels)
        if not found:
            raise BenchError(f"{path}: no PROJHEAP line (not a projection-serve-heap log?)")
        host = HOST.search(text)
        ctx.host.update({"role": "fleet", "name": worker or (host.group(3) if host else None)})


BENCH = ProjectionServeHeap()
