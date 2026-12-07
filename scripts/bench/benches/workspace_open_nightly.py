"""Workspace selection to visible transcript on a published macOS Nightly."""

import json
import math
from pathlib import Path
import re

from benchlib.bench import Bench, BenchError, Context

ARTIFACT = "artifacts/workspace-open-nightly.json"
ROUTES = ("local", "peer")


def duration(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


class WorkspaceOpenNightly(Bench):
    name = "workspace-open-nightly"
    summary = "Workspace selection to visible transcript on Nightly, local and loopback peer"
    units = "ms, count"
    owner = "chat performance"
    harness = "scripts/measure/workspace-open-nightly.sh"

    def run(self, ctx: Context) -> None:
        build = ctx.build.get("version")
        if not build or not str(build).isdigit():
            raise BenchError("workspace-open-nightly needs --build nightly or a numeric --arg build_version=VERSION")
        args = [f"build={build}"]
        args.extend(f"{key}={ctx.args[key]}" for key in ("pairs", "rows", "timeout") if key in ctx.args)
        if ctx.args.get("peer") == "cold":
            args.append("cold-peer")
        elif ctx.args.get("peer", "warm") != "warm":
            raise BenchError("workspace-open-nightly: --arg peer must be warm or cold")
        result = ctx.fleet_step(self.harness, args, ARTIFACT, step_class="isolated", display=True,
                                measurement=False, timeout=3600)
        if result.exit_code or result.artifact_path is None:
            raise BenchError(f"workspace-open-nightly: fleet job {result.job_id} left no report: {result.log_path}")
        self.ingest(ctx, result.artifact_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            report = json.loads(path.read_text())
            build, commit = report["build"], report["commit"]
            pairs, samples = report["pairs"], report["samples"]
            rows, timeout = report["history_rows"], report["timeout_s"]
            peer_route = report["remote_route"]
            cold = peer_route == "loopback_ws_cold"
            if (peer_route not in ("loopback_ws_warm", "loopback_ws_cold") or not re.fullmatch(r"[0-9]+", build)
                    or not re.fullmatch(r"[0-9a-f]{7,40}", commit)):
                raise ValueError("invalid build or peer route")
            if not (type(pairs) is int and 1 <= pairs <= 100 and type(rows) is int and rows >= 0
                    and type(timeout) is int and timeout > 0):
                raise ValueError("invalid pair count, row count, or timeout")
            expected = {(pair, route) for pair in range(1, pairs + 1) for route in ROUTES}
            if len(samples) != len(expected) or {(s["pair"], s["route"]) for s in samples} != expected:
                raise ValueError("missing or duplicate samples")
            setup_metrics = ("connect_rpc_ms", "daemon_wait_ms", "list_all_ms")
            peer_samples = [sample for sample in samples if sample["route"] == "peer"]
            setup = peer_samples if cold else [report["peer_setup"]]
            if not all(duration(sample[metric]) for sample in setup for metric in setup_metrics):
                raise ValueError("missing peer setup sample")
            for sample in samples:
                if not duration(sample["history_rpc_ms"]) or sample["history_events"] <= 0:
                    raise ValueError("missing history RPC sample")
                status = sample["status"]
                if status in ("paint_timeout", "paint_forced_reveal"):
                    continue
                if status != "painted" or not duration(sample["selection_ms"]) or not duration(sample["pane_ms"]):
                    raise ValueError("missing paint sample")
            if cold and any(not duration(sample["workspace_create_ms"])
                            or (sample["status"] == "painted" and not duration(sample["connect_to_paint_ms"]))
                            for sample in peer_samples):
                raise ValueError("missing cold peer timing")
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise BenchError(f"{path}: invalid or incomplete workspace-open-nightly report: {error}") from error
        expected_version, expected_commit = ctx.build.get("version"), ctx.build.get("sha")
        if expected_version and str(expected_version) != build:
            raise BenchError(f"expected Nightly {expected_version}, measured {build}")
        if expected_commit and not expected_commit.startswith(commit):
            raise BenchError(f"expected source {expected_commit}, measured {commit}")
        ctx.build.update(channel="nightly", version=build, sha=expected_commit or commit)
        labels = {"history_rows": rows, "timeout_s": timeout}
        for metric in setup_metrics:
            if cold:
                ctx.row(f"peer_{metric}", samples=[sample[metric] for sample in setup],
                        labels={**labels, "route": peer_route})
            else:
                ctx.row(f"peer_{metric}", setup[0][metric], "ms", labels=labels)
        for route in ROUTES:
            route_samples = [sample for sample in samples if sample["route"] == route]
            painted = [sample for sample in route_samples if sample["status"] == "painted"]
            route_labels = {**labels, "route": peer_route if route == "peer" else route}
            timeouts = sum(sample["status"] == "paint_timeout" for sample in route_samples)
            forced_reveals = len(route_samples) - len(painted) - timeouts
            ctx.row("paint_timeouts", timeouts, "count", n=pairs, labels=route_labels)
            if forced_reveals:
                ctx.row("paint_forced_reveals", forced_reveals, "count", n=pairs, labels=route_labels)
            for metric in ("selection_ms", "pane_ms"):
                ctx.row(metric, samples=[sample[metric] for sample in painted], labels=route_labels)
            ctx.row("dispatch_to_pane_ms", samples=[s["selection_ms"] - s["pane_ms"] for s in painted
                                                     if s["selection_ms"] >= s["pane_ms"]], labels=route_labels)
            ctx.row("history_rpc_ms", samples=[s["history_rpc_ms"] for s in route_samples], labels=route_labels)
            if cold and route == "peer":
                ctx.row("workspace_create_ms", samples=[s["workspace_create_ms"] for s in route_samples],
                        labels=route_labels)
                ctx.row("connect_to_paint_ms", samples=[s["connect_to_paint_ms"] for s in painted],
                        labels=route_labels)


BENCH = WorkspaceOpenNightly()
