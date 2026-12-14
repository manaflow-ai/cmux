"""Measure local incremental compilation of the macOS CmuxNextApp package scheme."""
from __future__ import annotations

import csv
import math
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context

HARNESS = "scripts/measure/native-app-build.sh"
OUT = ".build/native-app-build"
PHASES = ["cold", "no-change", "incremental", "warm-dependencies"]


class NativeAppBuild(Bench):
    name = "native-app-build"
    summary = "Native Swift app compilation with fresh and retained DerivedData"
    units = "s, x, bytes"
    owner = "cmux NEXT compilation performance"
    hosts = ("fleet",)
    harness = HARNESS
    version = "2"

    def run(self, ctx: Context) -> None:
        result = ctx.fleet_step(
            HARNESS, [ctx.arg("configuration", "nightly")],
            f"{OUT}/measurements.tsv", labels=("measure",), timeout=5400,
            ref=ctx.arg("ref") or ctx.build.get("sha"),
        )
        if result.exit_code or not result.artifact_path:
            raise BenchError(f"{self.name}: step {result.job_id or '?'} did not finish; see {result.log_path}")
        self.ingest(ctx, result.artifact_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        if path.is_dir():
            path /= "measurements.tsv"
        try:
            with path.open(newline="", encoding="utf-8") as source:
                rows = list(csv.DictReader(source, delimiter="\t"))
            if [row["phase"] for row in rows] != PHASES or any(row["result"] != "0" for row in rows):
                raise ValueError("expected four successful phases in order")
            if any(row["producer"] != "xcodebuild" or row["cache_policy"] != "disabled" for row in rows):
                raise ValueError("expected a verified xcodebuild producer and disabled caches in every phase")
            configurations = {row["configuration"] for row in rows}
            if len(configurations) != 1 or not configurations <= {"release", "nightly", "debug"}:
                raise ValueError("expected one supported configuration")
            measurements = [
                (row, float(row["wall_s"]), float(row["cpu_s"]), int(row["max_rss_bytes"]))
                for row in rows
            ]
            if any(not math.isfinite(wall) or not math.isfinite(cpu) or wall <= 0 or cpu < 0 or rss <= 0
                   or not math.isfinite(cpu / wall) for _, wall, cpu, rss in measurements):
                raise ValueError("missing or invalid resource measurement")
        except (OSError, KeyError, TypeError, ValueError) as error:
            raise BenchError(f"{self.name}: invalid receipt {path}: {error}") from error
        for row, wall, cpu, rss in measurements:
            labels = {"configuration": row["configuration"], "phase": row["phase"]}
            ctx.row("build_wall", wall, "s", labels=labels)
            ctx.row("build_cpu", cpu, "s", labels=labels)
            ctx.row("average_cores", cpu / wall, "x", labels=labels)
            ctx.row("maximum_rss", rss, "bytes", labels=labels)


BENCH = NativeAppBuild()
