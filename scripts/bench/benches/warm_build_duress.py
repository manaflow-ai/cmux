"""Warm build duress benches for the published session and helper-start harnesses."""
from __future__ import annotations

import json
import shlex
import subprocess
from pathlib import Path
from typing import Any

from benchlib.bench import Bench, BenchError, Context

PUBLISHED_HARNESS = "scripts/measure/warm-build-duress.sh"
HELPER_HARNESS = "scripts/measure/warm-build-duress.py"
PUBLISHED_MODES = ("live", "offline")


class WarmBuildDuress(Bench):
    name = "warm-build-duress"
    summary = "Warm build and long loaded agent session, plus helper-start offline chat-sim duress"
    units = "s, ms, count, MB"
    owner = "Leo asks ask-565db2cdaa ask-93dc918520"
    hosts = ("fleet",)
    harness = PUBLISHED_HARNESS
    version = "1"

    def published_command(self, ctx: Context, mode: str) -> list[str]:
        setup = "rust" if mode == "live" else "playwright"
        args = ["--mode", mode]
        for key in ("live_soak_secs", "live_samples", "live_soak_ticked", "offline_turns"):
            if ctx.arg(key):
                args.append(f"{key}={ctx.arg(key)}")
        return [
            "cmux-ci", "test", "--setup", setup, "--not-tests", "--timeout",
            str(ctx.arg("timeout") or 10800), "--artifact", str(ctx.workdir / f"{mode}-artifact"),
            "--", "bash", PUBLISHED_HARNESS, *args,
        ]

    def run(self, ctx: Context) -> None:
        mode = str(ctx.arg("mode", "all"))
        helper_requested = mode == "both" or any(
            ctx.arg(key) for key in ("helper", "build_command", "sessions", "turns", "profile")
        )
        if helper_requested:
            self.run_helper(ctx)
        else:
            self.run_published(ctx, mode)

    def run_published(self, ctx: Context, mode: str) -> None:
        if mode not in (*PUBLISHED_MODES, "all"):
            raise BenchError(f"warm-build-duress: mode must be live, offline, all or both, got {mode!r}")
        reports: list[Path] = []
        for selected in PUBLISHED_MODES if mode == "all" else (mode,):
            command = self.published_command(ctx, selected)
            if ctx.dry_run:
                print("dry run:", shlex.join(command))
                continue
            log = ctx.workdir / f"{selected}.log"
            with log.open("w", encoding="utf-8") as output:
                result = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, text=True, check=False)
            report = ctx.workdir / f"{selected}-artifact" / f"warm-build-duress-{selected}.json"
            if not report.exists():
                report = ctx.workdir / f"warm-build-duress-{selected}.json"
            if not report.exists():
                raise BenchError(
                    f"warm-build-duress/{selected}: cmux-ci exited {result.returncode} and left no report; {log}"
                )
            reports.append(report)
            if result.returncode:
                ctx.notes.append(f"warm-build-duress/{selected}: cmux-ci exited {result.returncode}; report retained")
        if ctx.dry_run:
            raise BenchError("dry run")
        for report in reports:
            self.ingest(ctx, report)

    def run_helper(self, ctx: Context) -> None:
        out = ".build/warm-build-duress/report.json"
        args = [
            "--out", out, "--mode", ctx.arg("mode", "both"), "--sessions", ctx.arg("sessions", "4"),
            "--turns", ctx.arg("turns", "20"), "--profile", ctx.arg("profile", "warm-debug"),
        ]
        if ctx.arg("timeout"):
            args += ["--timeout", ctx.arg("timeout")]
        if ctx.arg("helper"):
            args += ["--helper", ctx.arg("helper")]
        if ctx.arg("build_command"):
            args += ["--build-command", ctx.arg("build_command")]
        result = ctx.fleet_step(
            HELPER_HARNESS, args, out, labels=("measure", "duress"),
            timeout=int(ctx.arg("job_timeout", "3600")), ref=ctx.arg("ref") or ctx.build.get("sha"),
        )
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
        schema = report.get("schema")
        if schema == "cmux.warm-build-duress.v1":
            self.ingest_published(ctx, report, path)
        elif schema == "warm-build-duress/v1":
            self.ingest_helper(ctx, report, path)
        else:
            raise BenchError(f"warm-build-duress: {path} has an unknown schema {schema!r}")

    @staticmethod
    def ingest_published(ctx: Context, report: dict[str, Any], path: Path) -> None:
        mode = str(report.get("mode"))
        labels = {"mode": mode}
        if mode == "live":
            labels["load_chats"] = str(report.get("soak_load_chats"))
            for metric, key, unit in (
                ("warm_build", "warm_build_s", "s"), ("cold_build", "cold_build_s", "s"),
                ("soak_input_p95", "soak_input_p95_ms", "ms"), ("soak_wall", "soak_wall_s", "s"),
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
                ("sim_steps", "steps", "count"), ("simulated", "simulated_s", "s"),
                ("sim_wall", "wall_ms", "ms"), ("violations", "violations", "count"),
            ):
                value = report.get(key)
                if isinstance(value, (int, float)):
                    ctx.row(metric, value, unit, better="higher" if metric == "sim_steps" else "lower", labels=labels)
        else:
            raise BenchError(f"warm-build-duress: unknown published mode {mode!r} in {path}")
        if report.get("exit"):
            ctx.notes.append(f"{mode}: harness exit {report['exit']} ({path})")

    @staticmethod
    def ingest_helper(ctx: Context, report: dict[str, Any], path: Path) -> None:
        if not report.get("modes"):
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
