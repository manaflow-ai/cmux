"""native-120: native scroll, live resize and divider drag at 120 Hz in a DEV app, per phase.

Wraps scripts/cmux-next/native-120-bench.py (Leo, 2026-12-15: "i also just really want us at 120hz!!!"), run on a
fleet Mac's console on a 120 Hz virtual display by `scripts/measure/split-spring.sh --suite=native-120`, which
builds the ref's tagged DEV app first:

  cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/split-spring.sh \\
    --ref SHA --arg=--suite=native-120 --arg=--vdisplay=120 --artifact artifacts/split-spring/report.json
  scripts/bench/cmux-bench native-120 --import report.json --build SHA

  --arg phases=scroll-sidebar,scroll-tabs,scroll-chat,scroll-palette,scroll-popup,window-resize,divider-drag
  --arg rounds=2  --arg cpu_load=1 (measure under CPU load)

Rows, labels phase (and class for the per-class row):
  frame_ms                 every display-link frame interval of the phase's rounds (value = median; p50, p95, n)
  frames_over_8_33ms       frames longer than a 120 Hz frame (x1.2), summed over rounds
  dropped_120              120 Hz vsyncs missed (on a 120 Hz display), summed over rounds
  main_ms                  main-thread busy ms per frame (value = median; p95)
  update_tracking_areas    updateTrackingAreas calls in the phase, all classes, mean per round
  tracking_area_adds       addTrackingArea: calls, mean per round
  tracking_area_removes    removeTrackingArea: calls, mean per round
  class_tracking_churn     per view class (label `class`): updates + adds + removes, mean per round (top 15)
A phase that did not run (its view was not shown, an action refused) is a note, never a row.
"""
from __future__ import annotations

import json
from collections import defaultdict
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context

HARNESS = "scripts/cmux-next/native-120-bench.py"
FLEET_SCRIPT = "scripts/measure/split-spring.sh"
ARTIFACT = "artifacts/split-spring/report.json"
PASSED = ("phases", "rounds", "workspaces", "tabs", "prompts", "px_per_s", "seconds", "steps")


class Native120(Bench):
    name = "native-120"
    summary = "Native 120 Hz: tracking-area churn per class, frames over 8.33 ms and main-thread work per scroll/resize phase"
    units = "ms, count"
    owner = "native 120 Hz lane (native-120hz)"
    hosts = ("fleet",)
    harness = HARNESS
    version = "1"
    floors = {"frames_over_8_33ms": 2.0, "dropped_120": 2.0, "update_tracking_areas": 5.0, "tracking_area_adds": 5.0,
              "tracking_area_removes": 5.0, "class_tracking_churn": 5.0}

    def run(self, ctx: Context) -> None:
        args = ["--suite=native-120", f"--vdisplay={ctx.arg('vdisplay', '120')}"]
        for key in PASSED:
            value = ctx.arg(key)
            if value not in (None, ""):
                args.append(f"--{key.replace('_', '-')}={value}")
        if ctx.arg("cpu_load") not in (None, "", "0", "false"):
            args.append("--cpu-load")
        res = ctx.fleet_step(FLEET_SCRIPT, args=args, artifact=ARTIFACT, step_class="exclusive",
                             labels=("measure",), timeout=int(ctx.arg("timeout", "3600")),
                             ref=ctx.arg("ref") or ctx.build.get("sha"), display=True)
        if res.artifact_path is None:
            raise BenchError(f"native-120: fleet step {res.job_id or '?'} left no report; log {res.log_path}")
        self.ingest(ctx, res.artifact_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        path = Path(path)
        if path.is_dir():
            path = path / "report.json"
        try:
            report = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise BenchError(f"native-120: cannot read {path}: {error}") from error
        if not isinstance(report, dict) or report.get("suite") != "native-120":
            raise BenchError(f"native-120: {path} is not a native-120-bench.py report")
        display = report.get("display") or {}
        if display:
            ctx.notes.append(f"native-120: display {display.get('requested_hz')} Hz requested, vdisplay {display.get('vdisplay')}, "
                             f"refresh {display.get('refresh_ms')} ms")
        phases: dict[str, list[dict]] = defaultdict(list)
        for run in report.get("runs") or []:
            if not isinstance(run, dict) or run.get("sampled"):
                continue
            if run.get("error"):
                ctx.notes.append(f"native-120: {run.get('phase')} round {run.get('round')}: {run['error']}")
                continue
            phases[str(run.get("phase"))].append(run)
        if not phases:
            raise BenchError(f"native-120: {path} has no measured phase")
        for phase, runs in phases.items():
            at = {"phase": phase}
            frames = [r.get("frames") or {} for r in runs]
            intervals = [i for f in frames for i in f.get("intervals_ms") or []]
            busy = [b for f in frames for b in f.get("main_ms") or []]
            if intervals:
                ctx.row("frame_ms", unit="ms", samples=intervals, labels=at)
                ctx.row("frames_over_8_33ms", sum(f.get("over_8_33ms") or 0 for f in frames), "count", labels=at)
            if any(f.get("dropped_120") is not None for f in frames):
                ctx.row("dropped_120", sum(f.get("dropped_120") or 0 for f in frames), "count", labels=at)
            if busy:
                ctx.row("main_ms", unit="ms", samples=busy, labels=at)
            tracks = [r.get("tracking_areas") or {} for r in runs if "error" not in (r.get("tracking_areas") or {})]
            if not tracks:
                ctx.notes.append(f"native-120: {phase}: no tracking-area counts (not a DEV or bench build?)")
                continue
            n = len(tracks)
            for metric, key in (("update_tracking_areas", "updates"), ("tracking_area_adds", "adds"),
                                ("tracking_area_removes", "removes")):
                ctx.row(metric, sum(t.get(key) or 0 for t in tracks) / n, "count", n=n, labels=at)
            churn: dict[str, float] = defaultdict(float)
            for t in tracks:
                for c in t.get("classes") or []:
                    churn[str(c.get("class"))] += ((c.get("updates") or 0) + (c.get("adds") or 0) + (c.get("removes") or 0)) / n
            for cls, value in sorted(churn.items(), key=lambda kv: -kv[1])[:15]:
                ctx.row("class_tracking_churn", value, "count", n=n, labels={**at, "class": cls})


BENCH = Native120()
