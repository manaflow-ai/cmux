"""Warm dev/debug build duress on Linux: a live loaded session and offline chat-sim.

The shell harness keeps the source measurements and receipts together.  This adapter registers
the two modes with cmux-bench and sends each through the setup it actually needs (Rust for the
published build/soak, Playwright for Bun's offline simulator).
"""
from __future__ import annotations

import json
import shlex
import subprocess
from pathlib import Path
from typing import Any

from benchlib.bench import Bench, BenchError, Context

HARNESS = "scripts/measure/warm-build-duress.sh"
MODES = ("live", "offline")


class WarmBuildDuress(Bench):
    name = "warm-build-duress"
    summary = "Warm build and long loaded agent session, plus reducer-only offline chat-sim"
    units = "s, ms, count, MB"
    owner = "Leo asks ask-565db2cdaa ask-93dc918520"
    hosts = ("fleet",)
    harness = HARNESS
    version = "1"

    def command(self, ctx: Context, mode: str) -> list[str]:
        setup = "rust" if mode == "live" else "playwright"
        args = ["--mode", mode]
        for key in ("live_soak_secs", "live_samples", "live_soak_ticked", "offline_turns"):
            if ctx.arg(key):
                args.append(f"{key}={ctx.arg(key)}")
        return ["cmux-ci", "test", "--setup", setup, "--not-tests", "--timeout", str(ctx.arg("timeout") or 10800),
                "--artifact", str(ctx.workdir / f"{mode}-artifact"), "--", "bash", HARNESS, *args]

    def run(self, ctx: Context) -> None:
        reports: list[Path] = []
        for mode in MODES:
            command = self.command(ctx, mode)
            if ctx.dry_run:
                print("dry run:", shlex.join(command))
                continue
            log = ctx.workdir / f"{mode}.log"
            with log.open("w", encoding="utf-8") as output:
                result = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, text=True, check=False)
            report = ctx.workdir / f"{mode}-artifact" / f"warm-build-duress-{mode}.json"
            if not report.exists():
                # A controller can leave the log without copying an artifact on a failed step.
                report = ctx.workdir / f"warm-build-duress-{mode}.json"
            if not report.exists():
                raise BenchError(f"warm-build-duress/{mode}: cmux-ci exited {result.returncode} and left no report; {log}")
            reports.append(report)
            if result.returncode:
                ctx.notes.append(f"warm-build-duress/{mode}: cmux-ci exited {result.returncode}; report retained")
        if ctx.dry_run:
            raise BenchError("dry run")
        if not ctx.dry_run:
            for report in reports:
                self.ingest(ctx, report)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            report: Any = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise BenchError(f"warm-build-duress: cannot read {path}: {error}") from error
        if report.get("schema") != "cmux.warm-build-duress.v1":
            raise BenchError(f"warm-build-duress: {path} has the wrong schema")
        mode = str(report.get("mode"))
        labels = {"mode": mode}
        if mode == "live":
            labels["load_chats"] = str(report.get("soak_load_chats"))
            for metric, key, unit in (
                ("warm_build", "warm_build_s", "s"),
                ("cold_build", "cold_build_s", "s"),
                ("soak_input_p95", "soak_input_p95_ms", "ms"),
                ("soak_wall", "soak_wall_s", "s"),
                ("soak_rss_growth", "soak_rss_growth_mb", "MB"),
            ):
                value = report.get(key)
                if isinstance(value, (int, float)):
                    ctx.row(metric, value, unit, labels=labels)
            errors = report.get("soak_turn_errors")
            if isinstance(errors, (int, float)):
                ctx.row("soak_turn_errors", errors, "count", labels=labels)
        elif mode == "offline":
            for metric, key, unit in (
                ("sim_steps", "steps", "count"),
                ("simulated", "simulated_s", "s"),
                ("sim_wall", "wall_ms", "ms"),
                ("violations", "violations", "count"),
            ):
                value = report.get(key)
                if isinstance(value, (int, float)):
                    ctx.row(metric, value, unit, better="higher" if metric == "sim_steps" else "lower", labels=labels)
        else:
            raise BenchError(f"warm-build-duress: unknown mode {mode!r} in {path}")
        if report.get("exit"):
            ctx.notes.append(f"{mode}: harness exit {report['exit']} ({path})")


BENCH = WarmBuildDuress()
