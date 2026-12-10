"""large-session: one build on a small session and on a large one, compared.

Aziz, 2026-12-06: a session of 1,449 workspaces and about 250 Codex chats showed costs no check had caught (a new tab
re-ran work for every sidebar row; a new workspace and the launch slowed with the session's size). The GUI harness is
``scripts/cmux-next/large-session-bench.py``, run on an exclusive bench worker by the allowlisted
``scripts/measure/split-spring.sh --suite=large-session``; every agent is the mock Codex, no model.

Rows carry labels {arm, action}: arm is ``small`` (the control, same build, same Mac) or ``large``. Counts
(``rows_made``, ``main_task_runs``, ...) do not depend on the Mac and decide the harness's verdict; timed rows are
noisy and are for a trend. ``cmux-bench compare large-session@sha:A large-session@sha:B`` is the before/after.
"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from benchlib.bench import Bench, BenchError, Context


HARNESS = "scripts/cmux-next/large-session-bench.py"
FLEET_SCRIPT = "scripts/measure/split-spring.sh"
ARTIFACT = "artifacts/split-spring/report.json"
ARMS = ("small", "large")
# (phase, report key, metric, unit)
WINDOWS = (
    ("idle", "app_cpu_pct", "idle_app_cpu", "%"), ("idle", "daemon_cpu_pct", "idle_daemon_cpu", "%"),
    ("idle", "daemon_disk_write_bytes_per_min", "idle_daemon_disk_write", "bytes/min"),
    ("idle", "stall_ms_per_min", "idle_stall", "ms/min"),
    ("churn", "stall_ms_per_min", "churn_stall", "ms/min"), ("churn", "over_250ms", "churn_stalls_over_250ms", "count"),
    ("churn", "frame_p95_ms", "churn_frame_p95", "ms"), ("churn", "app_cpu_pct", "churn_app_cpu", "%"),
    ("scroll", "frame_p95_ms", "scroll_frame_p95", "ms"), ("scroll", "frames_missed", "scroll_frames_missed", "count"),
    ("relaunch", "first_window_frame_ms", "launch_first_window_frame", "ms"),
    ("seed", "s_per_workspace", "seed_per_workspace", "s"),
)
ACTION_COUNTS = ("rows_made", "rows_walked", "row_maps", "row_configures", "layout_rows", "list_reloads", "section_sets")
KNOBS = ("arms", "small_workspaces", "small_agents", "large_workspaces", "large_agents", "idle_seconds", "churn_seconds",
         "rounds", "rate", "burst_seconds", "load_chat_tabs", "lanes", "only_lanes")


def _number(value: Any) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    return None


class LargeSession(Bench):
    name = "large-session"
    summary = "A small and a large session (1,500 workspaces, 200 mock Codex chats) of one build: work per action, stalls, idle cost, launch"
    units = "count, ms, %, bytes/min"
    owner = "perf: the large-session stress check (Aziz, 2026-12-06)"
    hosts = ("fleet",)
    harness = HARNESS
    version = "2"  # 2: stalls are read from the hang journal by sequence at the shipped 50 ms threshold; chat tabs under load

    def run(self, ctx: Context) -> None:
        args = ["--suite=large-session", f"--config={ctx.arg('config', 'bench')}"]
        for key in KNOBS:
            value = ctx.arg(key)
            if value not in (None, ""):
                args.append(f"--{key.replace('_', '-')}={value}")
        labels = tuple(x for x in ctx.arg("labels", "bench").split(",") if x)
        res = ctx.fleet_step(FLEET_SCRIPT, args=args, artifact=ARTIFACT, step_class="exclusive", labels=labels,
                             timeout=int(ctx.arg("timeout", "5400")), ref=ctx.arg("ref") or ctx.build.get("sha"), display=True)
        if res.artifact_path is None:
            raise BenchError(f"large-session: fleet step {res.job_id or '?'} left no report artifact; log {res.log_path}")
        self.ingest(ctx, res.artifact_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            report = json.loads(Path(path).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise BenchError(f"large-session: cannot read {path}: {error}") from error
        arms = report.get("arms") if isinstance(report, dict) else None
        verdict = report.get("verdict") if isinstance(report, dict) else None
        if not isinstance(arms, dict) or verdict in (None, "skipped", "crashed", "blind"):
            # A run whose load was not there is not a measurement: nothing of it enters the ledger.
            raise BenchError(f"large-session: {path} is not a measured report (verdict {verdict}: {(report or {}).get('reasons')})")
        if report.get("macos"):
            ctx.host["os"] = f"macOS {report['macos']}"
        if report.get("host"):
            ctx.host["name"], ctx.host["role"] = str(report["host"]), "fleet"
        ctx.notes.append(f"large-session: verdict {verdict}" + "".join(f"; {r}" for r in (report.get("reasons") or [])[:4]))
        for line in report.get("warnings") or []:
            ctx.notes.append(f"large-session: {line}")
        measured = 0
        for arm in ARMS:
            entry = arms.get(arm)
            if not isinstance(entry, dict):
                continue
            for phase, key, metric, unit in WINDOWS:
                value = _number((entry.get(phase) or {}).get(key))
                if value is not None:
                    ctx.row(metric, value, unit, better="lower", labels={"arm": arm})
                    measured += 1
            for action, row in (entry.get("actions") or {}).items():
                if not isinstance(row, dict) or row.get("error"):
                    continue
                labels = {"arm": arm, "action": str(action)}
                for key in ACTION_COUNTS:
                    value = _number((row.get("counts") or {}).get(key))
                    if value is not None:
                        ctx.row(key, value, "count", better="lower", labels=labels)
                for key, metric, unit in (("main_task_runs", "main_task_runs", "count"), ("call_ms_p95", "call_p95", "ms"),
                                          ("max_gap_ms", "max_main_thread_gap", "ms")):
                    value = _number(row.get(key))
                    if value is not None:
                        ctx.row(metric, value, unit, better="lower", labels=labels)
                        measured += 1
            # The 2026-12-06 stall: per new agent chat tab made off screen while the mock chats stream.
            load = entry.get("chat_tab_load")
            if isinstance(load, dict) and not load.get("error") and not load.get("skipped"):
                for key, metric in (("median", "chat_tab_under_load_stalled_median"), ("max", "chat_tab_under_load_stalled_max")):
                    value = _number((load.get("stalled_ms_per_tab") or {}).get(key))
                    if value is not None:
                        ctx.row(metric, value, "ms", better="lower", labels={"arm": arm})
                        measured += 1
                value = _number(load.get("over_100ms"))
                if value is not None:
                    ctx.row("chat_tab_under_load_stalls_over_100ms", value, "count", better="lower", labels={"arm": arm})
        if not measured:
            raise BenchError(f"large-session: {path} contained no measured row")


BENCH = LargeSession()
