"""Registered bench for warm Debug/dev helper starts under live and offline chat duress."""
from __future__ import annotations

import json
import shlex
import sys
from pathlib import Path
from typing import Any

from benchlib.bench import REPO_ROOT, Bench, BenchError, Context

HARNESS = "scripts/measure/warm-build-duress.py"
OUT = ".build/warm-build-duress/report.json"


class WarmBuildDuress(Bench):
    name = "warm-build-duress"
    summary = "Warm Debug/dev helper starts during a long live session and offline chat-sim (p50/p95 and failures)"
    units = "ms, s, count"
    owner = "warm Debug/dev build duress (Leo ask-565db2cdaa)"
    hosts = ("fleet",)
    harness = HARNESS
    version = "1"

    def run(self, ctx: Context) -> None:
        args = ["--out", OUT, "--mode", ctx.arg("mode", "both"), "--sessions", ctx.arg("sessions", "4"),
                "--turns", ctx.arg("turns", "20"), "--profile", ctx.arg("profile", "warm-debug")]
        if ctx.arg("timeout"):
            args += ["--timeout", ctx.arg("timeout")]
        if ctx.arg("helper"):
            args += ["--helper", ctx.arg("helper")]
        if ctx.arg("build_command"):
            args += ["--build-command", ctx.arg("build_command")]
        result = ctx.fleet_step(HARNESS, args, OUT, labels=("measure", "duress"),
                                timeout=int(ctx.arg("job_timeout", "3600")), ref=ctx.arg("ref") or ctx.build.get("sha"))
        if result.artifact_path is None:
            raise BenchError(f"warm-build-duress: step {result.job_id or '?'} gave no report; log {result.log_path}")
        self.ingest(ctx, result.artifact_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        if path.is_dir():
            path = path / "report.json"
        try:
            report: Any = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise BenchError(f"warm-build-duress: cannot read {path}: {error}") from error
        if report.get("schema") != "warm-build-duress/v1" or not report.get("modes"):
            raise BenchError(f"warm-build-duress: {path} has no warm-build-duress/v1 modes")
        if report.get("host"):
            ctx.host["name"] = str(report["host"])
        build = report.get("build") or {}
        if build.get("s") is not None:
            ctx.row("warm_build_s", float(build["s"]), "s", labels={"profile": report.get("profile", "warm-debug")})
        if build.get("failure"):
            ctx.row("warm_build_failures", 1, "count", labels={"profile": report.get("profile", "warm-debug")})
        for mode in report["modes"]:
            labels = {"mode": str(mode.get("mode")), "profile": str(mode.get("profile", report.get("profile", "warm-debug")))}
            for name, metric in (("helper_start_ms", "helper_start_ms"), ("turn_ms", "turn_ms")):
                dist = mode.get(name) or {}
                if isinstance(dist.get("p50"), (int, float)) and isinstance(dist.get("p95"), (int, float)):
                    ctx.row(metric, dist["p50"], "ms", p50=dist["p50"], p95=dist["p95"], n=dist.get("n"), labels=labels)
            for key, metric in (("helper_failures", "helper_failures"), ("offline_turn_errors", "turn_errors"),
                                ("stranded", "stranded")):
                if isinstance(mode.get(key), (int, float)):
                    ctx.row(metric, mode[key], "count", labels=labels)
            if mode.get("failure_behavior"):
                ctx.notes.append(f"{mode['mode']}: {mode['failure_behavior']}")


BENCH = WarmBuildDuress()
