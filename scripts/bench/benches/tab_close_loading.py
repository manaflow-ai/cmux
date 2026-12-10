"""Import tab-strip timings from a private Chromium Cmd-W capture."""
from __future__ import annotations

import json
import math
from pathlib import Path
import re

from benchlib.bench import Bench, BenchError, Context


METRICS = ("motion_ms", "removal_ms")


def interval(value):
    return (isinstance(value, list) and len(value) == 2
            and all(type(point) in (int, float) and math.isfinite(point) for point in value)
            and 0 <= value[0] <= value[1])


class TabCloseLoading(Bench):
    name = "tab-close-loading"
    summary = "Native Cmd-W to tab-strip motion and removal during a Chromium navigation"
    units = "ms, count"
    owner = "Browser performance"
    hosts = ("anywhere",)
    harness = "scripts/measure/tab-close-loading.py"
    version = "1"

    def run(self, ctx: Context) -> None:
        raise BenchError(f"read a capture directory with {self.harness} read, then use --import PATH --build SHA")

    def ingest(self, ctx: Context, path: Path) -> None:
        if not re.fullmatch(r"[a-f0-9]{40}", ctx.build.get("sha") or ""):
            raise BenchError("tab-close-loading requires --build with the captured app's full source SHA")
        workload = ctx.arg("workload", "streaming")
        proof = {"streaming": "stream_confirmed_at_input", "renderer-stall": "renderer_stall_verified"}.get(workload)
        if proof is None:
            raise BenchError("workload must be streaming or renderer-stall")

        try:
            report = json.loads(path.read_text())
            job, step, worker = (report[field] for field in ("job", "capture_step", "worker"))
            if not all(isinstance(value, str) and re.fullmatch(r"[a-f0-9]{24}", value) for value in (job, step)):
                raise ValueError("invalid build or capture job ID")
            if not isinstance(worker, str) or not worker.strip():
                raise ValueError("missing display worker")
            trials = report["trials"]
            if not 1 <= len(trials) <= 10 or [t["trial"] for t in trials] != list(range(1, len(trials) + 1)):
                raise ValueError("missing or duplicate trials")
            measurements = [t["timings"] for t in trials if t[proof] is True and t["timings"] is not None]
            if not all(interval(item[metric]) for item in measurements for metric in METRICS):
                raise ValueError("invalid motion or removal interval")
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise BenchError(f"{path}: invalid tab-close-loading report: {error}") from error

        if not measurements:
            raise BenchError(f"no verified {workload} timings in {step}")
        ctx.host["name"] = worker
        ctx.notes.append(f"Capture {step} used build job {job}")
        labels = {"workload": workload}
        ctx.row("verified_trials", len(measurements), "count", n=len(trials), better="higher", labels=labels)
        for name in METRICS:
            for index, bound in enumerate(("lower", "upper")):
                ctx.row(f"{name}_{bound}", samples=[sample[name][index] for sample in measurements], labels=labels)


BENCH = TabCloseLoading()
