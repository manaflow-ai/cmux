"""Opt-in fleet measurement of absolute Swift fixture costs. See scripts/bench/README.md."""
from __future__ import annotations

import json
import math
import re
import sys
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context, REPO_ROOT

sys.path.insert(0, str(REPO_ROOT / "scripts"))
try:
    from measure.swift_policy import ARMS, OUT, plan
finally:
    sys.path.pop(0)


class SwiftPolicy(Bench):
    name = "swift-policy"
    summary = "CmuxNextCompat AppKit fixture with independent optimization and inactive detector flags"
    owner = "cmux NEXT performance"
    units = "bytes, ms, %"
    harness = "scripts/measure/swift_policy.py"
    hosts = ("fleet",)

    def run(self, ctx: Context):
        sha = ctx.build.get("sha")
        if ctx.build.get("channel") != "sha" or not re.fullmatch("[0-9a-f]{40}", sha or ""):
            raise BenchError("swift-policy requires --build SHA")
        if not ctx.dry_run and ctx.arg("spare", "") != "confirmed":
            raise BenchError("verify a healthy spare bench worker first, then pass --arg spare=confirmed")
        result = ctx.fleet_step(self.harness, ["--fleet"], OUT, display=True, ref=sha, timeout=1200)
        if not result.artifact_path or result.exit_code:
            raise BenchError(f"swift-policy failed on {result.job_id}, see {result.log_path}")
        self.ingest(ctx, result.artifact_path)

    def ingest(self, ctx, path):
        try:
            data = json.loads(path.read_text())
            sha = data["sha"]
            if not re.fullmatch("[0-9a-f]{40}", sha) or ctx.build.get("sha") not in (None, sha):
                raise ValueError("wrong source")
            samples = data["samples"]
            expected = list(plan())
            if len(samples) != len(expected):
                raise ValueError("incomplete run")
            for row, item in zip(samples, expected):
                modules = ["CmuxNextCompat", "Probe"] if item["round"] == 0 else []
                if (row["modules"] != modules or any(row[k] != v for k, v in item.items())
                        or row["active"] is not False or row["compiled"] is not item["compiled"]):
                    raise ValueError("unexpected arm, order, identity or detector state")
                values = [row[k] for k in ("build_ms", "window_ms", "binary_bytes", "app_bytes", "loop_ms")]
                if len(row["updates_ms"]) != 32 or any(
                    type(v) not in (float, int) or not math.isfinite(v) or v < 0
                    for v in values + row["updates_ms"] + [row["idle_pct"]]
                ) or min(values) <= 0:
                    raise ValueError("invalid samples")
            ctx.build.update(sha=sha, channel="sha")
            ctx.host.update(chip=data["chip"], os=data["os"])
            ctx.notes.append(f"job {data['job']}, {data['swift']}, SDK {data['sdk']}, Atomics {data['atomics']}")
        except (ValueError, KeyError, TypeError, OSError) as error:
            raise BenchError(f"invalid swift-policy report: {error}") from error

        for arm in ARMS:
            rows = [row for row in samples if row["arm"] == arm]
            labels = {"arm": arm}
            ctx.row("clean_build_ms", rows[0]["build_ms"], labels=labels)
            ctx.row("warm_noop_ms", samples=[r["build_ms"] for r in rows[1:]], labels=labels)
            for metric in ("binary_bytes", "app_bytes"):
                ctx.row(metric, rows[0][metric], "bytes", labels=labels)
            for metric, unit in (("window_ms", "ms"), ("loop_ms", "ms"), ("idle_pct", "%")):
                ctx.row(metric, unit=unit, samples=[r[metric] for r in rows], labels=labels)
            ctx.row("text_update_ms", samples=[v for r in rows for v in r["updates_ms"]], labels=labels)


BENCH = SwiftPolicy()
