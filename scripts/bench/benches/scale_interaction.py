"""scale-interaction: everyday pane and tab actions in a session of over a thousand workspaces.

Reported 2026-12-03: opening a split, closing a tab, a new tab, zoom, pane focus and a switch between two browser
tabs lag in a session of about 1,200 workspaces. The sidebar is gated at that scale (scale-fixture); this bench
measures the actions themselves, in one session that has a lot of everything (terminals, browser pages, workspaces,
splits, columns, tabs), in three states of it:

  light        the measured workspaces only
  scale        after the background is open (terminal, page, grid and column workspaces, 1,100 agent chats), quiet
  scale_churn  as scale, while terminals print and chats change state: agents at work elsewhere

The measured workspaces are the same in all three, so `scale` against `light` is what the size of the session
costs an action, and `scale_churn` against `scale` what its activity costs.

The GUI harness is ``scripts/cmux-next/scale-interaction-bench.py``, run on an exclusive bench worker by the
allowlisted ``scripts/measure/split-spring.sh --suite=scale-interaction``. Rows carry labels {phase, flow} and, for
a timed action, {op}. ``cmux-bench compare scale-interaction@sha:A scale-interaction@sha:B`` is the before/after of
a change; it is not a gate.
"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from benchlib.bench import Bench, BenchError, Context


HARNESS = "scripts/cmux-next/scale-interaction-bench.py"
FLEET_SCRIPT = "scripts/measure/split-spring.sh"
ARTIFACT = "artifacts/split-spring/report.json"
PHASES = ("light", "scale", "scale_churn")

# A timed column of an action (the harness's `ops`): (report key, metric, unit). The value is the median.
TIMED = (
    ("visible_ms", "visible", "ms"),            # the key to the first display frame that shows the result
    ("key_ms", "key", "ms"),                    # the key's own turn on the main thread
    ("state_ms", "state", "ms"),                # the socket saw the result (read every 5 ms: an upper bound)
    ("call_ms", "call", "ms"),
    ("commit_ms", "commit", "ms"),              # the app's own probe: the commit that shows the result
    ("commit_end_ms", "commit_end", "ms"),
    ("apply_ms", "apply", "ms"),
    ("settled_ms", "settled", "ms"),
    ("confirmed_ms", "confirmed", "ms"),
    ("committed_ms", "committed", "ms"),
    ("input_ms", "input", "ms"),
    ("chrome_ms", "chrome", "ms"),
    ("page_ms", "page", "ms"),
    ("cold_ms", "cold", "ms"),
    ("frames_to_visible", "frames_to_visible", "count"),
    ("late_vsyncs", "late_vsyncs", "count"),
    ("late_end_vsyncs", "late_end_vsyncs", "count"),
)
# Forwarded as `--key value` to the harness when given with --arg (the harness's own defaults otherwise).
KNOBS = ("workspaces", "terminal_workspaces", "page_workspaces", "grid_workspaces", "grid_terminals",
         "column_workspaces", "strip_columns", "runs", "busy_terminals", "churn_lanes", "held", "phases", "flows")


def _number(value: Any) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    return None


class ScaleInteraction(Bench):
    name = "scale-interaction"
    summary = ("Pane and tab actions (new tab, close, split, zoom, focus, tab and workspace switch, new column) in a "
               "session of over a thousand workspaces: time to visible, main-thread share, missed frames, stalls")
    units = "ms, %, count"
    owner = "perf: actions at session scale"
    hosts = ("fleet",)
    harness = HARNESS
    version = "1"
    # A stall count of 0 against 1 is not a regression by itself; a time under one 120 Hz frame is noise.
    floors = {"stalls": 2, "missed_frames": 4, "main_busy": 2.0}

    def run(self, ctx: Context) -> None:
        phases = ctx.arg("phases", ",".join(PHASES))
        unknown = [p for p in phases.split(",") if p and p not in PHASES]
        if unknown:
            raise BenchError(f"scale-interaction: unknown phases {unknown}; known: {','.join(PHASES)}")
        args = ["--suite=scale-interaction"]
        for key in KNOBS:
            value = ctx.arg(key)
            if value not in (None, ""):
                args += [f"--{key.replace('_', '-')}", str(value)]
        # The harness makes its own virtual display (two arguments: split-spring.sh reads only `--vdisplay=HZ`), so
        # the run has a 120 Hz main display also on a Mac that keeps a virtual display for its GUI session.
        vdisplay = ctx.arg("vdisplay", "120")
        if vdisplay not in (None, "", "0"):
            args += ["--vdisplay", str(vdisplay)]
        if ctx.arg("sample") not in (None, "", "0"):
            args.append("--sample")  # a fourth phase under `sample`: call graphs, no compared numbers
        if ctx.arg("config"):
            args.append(f"--config={ctx.arg('config')}")
        labels = tuple(x for x in ctx.arg("labels", "bench").split(",") if x)
        res = ctx.fleet_step(
            FLEET_SCRIPT,
            args=args,
            artifact=ARTIFACT,
            step_class="exclusive",
            labels=labels,
            timeout=int(ctx.arg("timeout", "9000")),
            ref=ctx.arg("ref") or ctx.build.get("sha"),
            display=True,
        )
        path = res.artifact_path
        if path is None:
            raise BenchError(f"scale-interaction: fleet step {res.job_id or '?'} left no report artifact; log {res.log_path}")
        self.ingest(ctx, path)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            report = json.loads(Path(path).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise BenchError(f"scale-interaction: cannot read {path}: {error}") from error
        phases = report.get("phases") if isinstance(report, dict) else None
        if not isinstance(phases, dict) or not isinstance(report.get("session"), dict):
            raise BenchError(f"scale-interaction: {path} is not a scale-interaction report (missing phases or session)")
        if report.get("host"):
            ctx.host["name"] = str(report["host"])
            ctx.host["role"] = "fleet"
        if report.get("error"):
            ctx.notes.append(f"scale-interaction: the run ended early: {report['error']}")
        session = report["session"]
        made = session.get("made") or {}
        ctx.notes.append("scale-interaction: session " + ", ".join(f"{made[k]} {k}" for k in sorted(made)))
        for line in session.get("notes") or []:
            ctx.notes.append(f"scale-interaction: {str(line)[:200]}")
        memory = report.get("host_memory") if isinstance(report.get("host_memory"), dict) else {}
        measured = 0
        for phase, flows in phases.items():
            if not isinstance(flows, dict) or phase == "sampled":
                continue  # `sampled` ran under the sampler, which slows the app: call graphs, no rows
            free = _number((memory.get(phase) or {}).get("free_percent"))
            if free is not None:
                # A condition of the run, not a result of the app: a phase that swapped is not compared as if it had not.
                ctx.row("host_free_memory", free, "%", better="none", labels={"phase": str(phase)})
            for flow, entry in flows.items():
                if not isinstance(entry, dict):
                    continue
                if entry.get("error"):
                    ctx.notes.append(f"scale-interaction {phase}/{flow}: {str(entry['error'])[:200]}")
                if entry.get("not_measured"):
                    # The build has no timing hook for the flow: a note, and no row (never a zero).
                    ctx.notes.append(f"scale-interaction {phase}/{flow}: {str(entry['not_measured'])[:300]}")
                    continue
                labels = {"phase": str(phase), "flow": str(flow)}
                rows = 0
                for op, stats in (entry.get("ops") or {}).items():
                    if not isinstance(stats, dict):
                        continue
                    for key, metric, unit in TIMED:
                        column = stats.get(key)
                        if not isinstance(column, dict) or _number(column.get("p50")) is None:
                            continue
                        n = column.get("n")
                        ctx.row(metric, _number(column["p50"]), unit, p50=_number(column["p50"]),
                                p95=_number(column.get("p95")), n=n if isinstance(n, int) and n >= 1 else None,
                                labels={**labels, "op": str(op)})
                        rows += 1
                frames = entry.get("frames") if isinstance(entry.get("frames"), dict) else {}
                seconds = _number(entry.get("seconds"))
                busy = _number(frames.get("main_total_ms"))
                count = frames.get("frames")
                n = count if isinstance(count, int) and count >= 1 else None
                if busy is not None and seconds:
                    ctx.row("main_busy", round(100.0 * busy / (seconds * 1000.0), 2), "%", n=n, labels=labels)
                    rows += 1
                if _number(frames.get("missed")) is not None:
                    ctx.row("missed_frames", _number(frames["missed"]), "count", n=n, labels=labels)
                    rows += 1
                stalls = entry.get("stalls") if isinstance(entry.get("stalls"), dict) else {}
                for key, metric, unit in (("count", "stalls", "count"), ("total_ms", "stall_total", "ms"),
                                          ("max_gap_ms", "main_gap_max", "ms")):
                    value = _number(stalls.get(key))
                    if value is not None:
                        ctx.row(metric, value, unit, labels=labels)
                        rows += 1
                if rows:
                    measured += 1
        if not measured:
            raise BenchError(f"scale-interaction: {path} contained no measured flow")


BENCH = ScaleInteraction()
