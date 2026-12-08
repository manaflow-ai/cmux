#!/usr/bin/env python3
"""The summary of one large-session-run-here.sh run: every run's verdict, the stall repro, each metric's spread, base
against head, and which metrics held still enough to gate on.

  large_session_summary.py --run DIR [--base SHA --head SHA --harness SHA --host NAME]

DIR holds `<side>-<n>/report.json` (side `base` or `head`, large-session-bench.py's report). It writes DIR/summary.json
and DIR/summary.html (one file, no network) and prints the lines a caller over ssh reads.

A metric is a `count` (rows, runs, stalls, refusals: what the app did, the same on any Mac) or a `time` (ms, %, bytes:
what this Mac took). With three or more runs of a side it is `stable` when its values stay within STABLE_PCT of their
median (or within STABLE_ABS of each other when the median is small): only a stable metric is a gate candidate, and a
difference between base and head counts as a change only when it is larger than both sides' spread.
A row that failed in a run (a refused action, chat tabs that were not made) gives no number for that run; the run's other
rows still count. A run with no report is listed and has no numbers.
"""

from __future__ import annotations

import argparse, glob, html, json, os, statistics, sys

STABLE_PCT = 10.0  # a stable metric's values lie within this share of their median
STABLE_ABS = 1.0   # or this close to each other (medians under 10: a count of 0, 1, 2)
CHANGE_PCT = 10.0  # base against head: less than this is no change, whatever the spread
MEASURED = ("pass", "fail")
COUNT_WORDS = ("counts.", "main_task_runs", "over_100ms", "over_250ms", "refusals", "stalls", "watched.", "frames_missed")


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def kind_of(metric: str) -> str:
    """`count` or `time` (pure)."""
    return "count" if any(word in metric for word in COUNT_WORDS) else "time"


def flatten(report: dict) -> dict:
    """{metric name: number} of one report: per arm, the actions' counts and times, the chat tabs under load, the
    bursts, the idle and churn windows, the relaunch (pure). An action or window that failed gives no metric."""
    out: dict = {}

    def put(name, value):
        value = number(value)
        if value is not None:
            out[name] = value

    for arm, body in (report.get("arms") or {}).items():
        if not isinstance(body, dict) or body.get("not_run"):
            continue
        for action, row in (body.get("actions") or {}).items():
            if not isinstance(row, dict) or row.get("error"):
                continue
            for counter, value in (row.get("counts") or {}).items():
                put(f"{arm}.{action}.counts.{counter}", value)
            for key in ("main_task_runs", "call_ms_p95", "max_gap_ms", "stall_ms", "over_100ms"):
                put(f"{arm}.{action}.{key}", row.get(key))
            for owner, value in (row.get("watched_owner_runs") or {}).items():
                put(f"{arm}.{action}.watched.{owner}", value)
        load = body.get("chat_tab_load") or {}
        if load and not load.get("error") and not load.get("skipped"):
            for key in ("min", "median", "max"):
                put(f"{arm}.chat_tab_load.stalled_ms_per_tab.{key}", (load.get("stalled_ms_per_tab") or {}).get(key))
                put(f"{arm}.chat_tab_load.excess_ms_per_tab.{key}", (load.get("excess_ms_per_tab") or {}).get(key))
            put(f"{arm}.chat_tab_load.control_stalled_ms_per_window.median", (load.get("control_stalled_ms_per_window") or {}).get("median"))
            for key in ("longest_ms", "over_100ms", "over_250ms", "stall_ms"):
                put(f"{arm}.chat_tab_load.{key}", load.get(key))
            for owner, value in (load.get("watched_owner_runs") or {}).items():
                put(f"{arm}.chat_tab_load.watched.{owner}", value)
        for burst, row in (body.get("bursts") or {}).items():
            if not isinstance(row, dict):
                continue
            for key in ("steps_per_s", "stall_ms_per_min", "over_100ms", "over_250ms", "frame_p95_ms", "max_gap_ms", "frames_missed",
                        "refusals", "main_task_runs"):
                put(f"{arm}.burst_{burst}.{key}", row.get(key))
            put(f"{arm}.burst_{burst}.call_ms_p95", (row.get("call_ms") or {}).get("p95"))
            for counter in ("rows_made", "rows_walked", "row_maps", "ffi_calls"):
                put(f"{arm}.burst_{burst}.counts.{counter}", (row.get("counts") or {}).get(counter))
        for window in ("idle", "churn"):
            row = body.get(window) or {}
            for key in ("app_cpu_pct", "daemon_cpu_pct", "stall_ms_per_min", "over_100ms", "over_250ms", "frame_p95_ms",
                        "disk_write_bytes_per_s", "memory_mb"):
                put(f"{arm}.{window}.{key}", row.get(key))
        for key in ("first_window_frame_ms", "main_ms", "model_loaded_s", "ready_s"):
            put(f"{arm}.relaunch.{key}", (body.get("relaunch") or {}).get(key))
        lanes = body.get("competitors") or {}
        conform = (lanes.get("sidebar") or {}).get("summary") or {}
        if conform:
            put(f"{arm}.sidebar.diff_total", conform.get("diff_total"))
            put(f"{arm}.sidebar.scenarios_with_diffs", len(conform.get("scenarios_with_diffs") or {}))
            put(f"{arm}.sidebar.expect_failed", len(conform.get("expect_failed") or {}))
            put(f"{arm}.sidebar.fuzz_failed_steps", conform.get("fuzz_failed_steps"))
        back = lanes.get("sidebar_relaunch") or {}
        for key in ("wrong_values_shown", "settled_diffs", "lost"):
            put(f"{arm}.sidebar_relaunch.{key}", back.get(key))
        # The scroll-frames lane (large_session_lane_scroll_frames.py): per scenario, the frames and the counted work.
        scroll = lanes.get("scroll_frames") or {}
        for part in (scroll, scroll.get("after_relaunch") or {}):
            for scenario, row in ((part.get("summary") if isinstance(part, dict) else None) or {}).items():
                for key, value in (row or {}).items():
                    put(f"{arm}.scroll_frames.{scenario}.{key}", value)
        put(f"{arm}.seed.s_per_workspace", (body.get("seed") or {}).get("s_per_workspace"))
        put(f"{arm}.scroll.frame_p95_ms", (body.get("scroll") or {}).get("frame_p95_ms"))
    return out


def spread(values: list) -> dict:
    """{n, median, min, max, spread_pct, stable} of one metric's values on one side (pure). `stable` is None with
    fewer than three values: two runs say nothing about noise."""
    values = [v for v in values if number(v) is not None]
    if not values:
        return {"n": 0}
    mid, low, high = statistics.median(values), min(values), max(values)
    pct = round((high - low) / abs(mid) * 100, 1) if mid else (0.0 if high == low else None)
    stable = None
    if len(values) >= 3:
        stable = (high - low) <= STABLE_ABS if abs(mid) < 10 else (pct is not None and pct <= STABLE_PCT)
    return {"n": len(values), "median": round(mid, 3), "min": round(low, 3), "max": round(high, 3), "spread_pct": pct, "stable": stable}


def compare(base: dict, head: dict) -> dict:
    """Head against base for one metric (pure): {delta, delta_pct, changed}. `changed` needs a difference of the
    medians over CHANGE_PCT that the two sides' ranges do not overlap; None when a side has no value."""
    if not base.get("n") or not head.get("n"):
        return {"delta": None, "delta_pct": None, "changed": None}
    delta = head["median"] - base["median"]
    pct = round(delta / abs(base["median"]) * 100, 1) if base["median"] else None
    apart = head["min"] > base["max"] or head["max"] < base["min"]
    big = abs(delta) > STABLE_ABS and (pct is None or abs(pct) > CHANGE_PCT)
    return {"delta": round(delta, 3), "delta_pct": pct, "changed": bool(apart and big)}


def summarize(runs: list, meta: dict | None = None) -> dict:
    """The summary of `runs` ([{"side", "n", "report"}]) (pure)."""
    rows, sides = [], {}
    for run in runs:
        report = run["report"] if isinstance(run.get("report"), dict) else {}
        measured = report.get("verdict") in MEASURED
        repro = report.get("repro") or {}
        rows.append({"side": run["side"], "n": run["n"], "verdict": report.get("verdict") or "no report",
                     "reasons": [str(r)[:300] for r in (report.get("reasons") or [])[:4]], "reasons_total": len(report.get("reasons") or []),
                     "seconds": report.get("seconds"), "host": report.get("host"),
                     "count_rows": len(report.get("count_rows") or []),
                     "count_rows_failed": sum(1 for r in report.get("count_rows") or [] if not r.get("ok")),
                     "reproduced": repro.get("reproduced"), "repro_large": repro.get("large"),
                     "perfect": [{"name": p.get("name"), "pass": p.get("pass"), "detail": str(p.get("detail"))[:300]}
                                 for p in report.get("perfect") or []],
                     "sizes": report.get("sizes"), "host_state": report.get("run_here"), "warnings": [str(w)[:300] for w in (report.get("warnings") or [])[:6]],
                     "scroll": scroll_block(report), "scroll_input": scroll_input(report)})
        # A metric of a row that ran is a number whatever the verdict said about another row; a run with no arms
        # (skipped, crashed) has none.
        for metric, value in flatten(report).items():
            sides.setdefault(run["side"], {}).setdefault(metric, []).append(value)
        rows[-1]["measured"] = measured
    metrics = {}
    for metric in sorted({m for side in sides.values() for m in side}):
        entry = {"kind": kind_of(metric)}
        for side in ("base", "head"):
            if side in sides:
                entry[side] = spread(sides[side].get(metric) or [])
        if "base" in entry and "head" in entry:
            entry.update(compare(entry["base"], entry["head"]))
        metrics[metric] = entry
    judged = [m for m, e in metrics.items() if any((e.get(s) or {}).get("stable") is not None for s in ("base", "head"))]
    stable = [m for m in judged if all((metrics[m].get(s) or {}).get("stable") is not False for s in ("base", "head") if s in metrics[m])]
    out = {"meta": meta or {}, "runs": rows, "metrics": metrics,
           "noise": {"judged": len(judged), "stable": sorted(stable), "unstable": sorted(set(judged) - set(stable)),
                     "rule": f"three or more runs of a side; values within {STABLE_PCT:g}% of their median, or within {STABLE_ABS:g} of each other when the median is under 10"},
           "changed": sorted((m for m, e in metrics.items() if e.get("changed")), key=lambda m: -abs(metrics[m].get("delta_pct") or 0))}
    # The repro is the base's to show (the head is the fix); with one side only, that side's. The sides are the runs'
    # own, not the metrics': a run with no report has no metric and is still a run that measured nothing.
    ran = {r["side"] for r in rows}
    reproduced = [r["reproduced"] for r in rows if r["side"] == "base" or len(ran) == 1]
    out["repro"] = {"runs": len(reproduced), "reproduced": sum(1 for r in reproduced if r is True),
                    "not_measured": sum(1 for r in reproduced if r is None)}
    return out


SCROLL_NOISE_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "large_session_scroll_noise.json")
# The scenarios the gate judges: a person's scroll idle, and under load the wheel fling and the flick. Every other
# scenario is told, whole, beside them and judges nothing: the still (load alone) moved between 20% and 43% dropped
# over three runs of one build (run 20261208T052536Z-69141) and joins when its spread is smaller than what it has to
# judge; the late, second-ramp, pointer, slow, burst, collapsed, pinned and launch scenarios are controls and context.
SCROLL_GATED = ("idle_wheel_fling", "stress_wheel_fling", "stress_flick")
# The scenarios a verify must have measured on head once base measured them (the lane ran).
SCROLL_REQUIRED = SCROLL_GATED
# The lane's scenarios in the order it runs them: a page shows this whole block per side, never one row of it.
SCROLL_BLOCK = ("idle_wheel_fling", "idle_flick", "idle_slow", "stress_wheel_fling", "stress_wheel_fling_pointer", "stress_flick",
                "stress_slow", "stress_burst", "stress_still", "stress_wheel_fling_late", "stress_still_late",
                "stress_wheel_fling_filmed", "collapsed_flick", "pinned_flick", "after_load_flick", "between_ramps_still",
                "ramp2_still", "ramp2_wheel_fling", "launch_flick")
SCROLL_SHOWN = ("frames", "expected_frames", "dropped_pct", "main_ms_per_frame", "main_p95_ms", "frame_p95_ms", "worst_ms", "stalls",
                "stall_ms", "turns_still_running", "error", "not_applicable", "warning", "slices", "sampled_slice", "unsampled_dropped_pct",
                "stall_owners", "hover_card", "card_warning", "sampler_cost", "input", "input_warning", "event_errors", "spare_pool")
# The lane's flags (a state of the row, never a quantity) and the numbers it tells beside the gated ones: neither gets
# a threshold, neither is judged by one.
SCROLL_FLAGS = ("hover_card", "sample_failed", "input_app", "input_unknown")
SCROLL_TOLD = ("spare_stalls", "spare_ms", "spare_during_scroll_stalls", "spare_during_scroll_ms", "spare_before_scroll_ms_into_it")
# How a page names the path a side's scroll took into the app (the lane's `input.path`).
SCROLL_PATHS = {"app": "app path", "short": "short path", "unknown": "path not proved"}


def scroll_block(report: dict) -> dict:
    """What a page shows of one run's scroll-frames lane (pure): {arm: {scenario: {...}}} with each scenario's frames,
    who owned its stalls (`stall_owners`), a long still's slices, the main thread's sample and `path`: the path its
    scroll took into the app ("app", "short", "unknown"; absent from a lane that did not read it). {} when the lane
    did not run."""
    out: dict = {}
    for arm, body in (report.get("arms") or {}).items():
        lane = ((body if isinstance(body, dict) else {}).get("competitors") or {}).get("scroll_frames") or {}
        scenarios = dict(lane.get("scenarios") or {}) if isinstance(lane, dict) else {}
        again = (lane.get("after_relaunch") or {}) if isinstance(lane, dict) else {}
        scenarios.update(again.get("scenarios") or {})
        rows = {}
        for name, row in scenarios.items():
            if not isinstance(row, dict):
                continue
            kept = {key: row[key] for key in SCROLL_SHOWN if row.get(key) is not None}
            took = ((again if name in (again.get("scenarios") or {}) else lane).get("input") or {}).get("path")
            if took:  # a scenario whose own events were not all counted is not proved, whatever the side's path
                kept["path"] = "unknown" if took == "app" and (row.get("input") or {}).get("all_dispatched") is not True else took
            sample = row.get("main_thread_sample")
            if isinstance(sample, dict):
                kept["main_thread_sample"] = {key: sample.get(key) for key in ("thread", "chosen_by", "samples", "ms_per_sample", "sampled_ms",
                                                                              "idle_ms", "busy_ms", "app_ms", "sum", "thread_warning", "failed",
                                                                              "error", "by_first_app_frame", "by_deepest_app_frame",
                                                                              "no_app_frame") if sample.get(key) is not None}
            if isinstance(row.get("movie"), dict):
                kept["movie"] = row["movie"].get("path")
            rows[name] = kept
        if rows:
            out[arm] = rows
    return out


def scroll_input(report: dict) -> dict:
    """How one run's lane proved the path its scroll took into the app (pure): {arm: the lane's `input`}. {} when the
    lane did not run or did not read it."""
    out: dict = {}
    for arm, body in (report.get("arms") or {}).items():
        lane = ((body if isinstance(body, dict) else {}).get("competitors") or {}).get("scroll_frames") or {}
        if isinstance(lane, dict) and isinstance(lane.get("input"), dict):
            out[arm] = {key: lane["input"].get(key) for key in ("path", "why", "events", "scrolls_dispatched", "interacting_after", "proved_by")
                        if lane["input"].get(key) is not None}
    return out


def scroll_rules(path: str | None = None) -> dict:
    """The scroll gate's thresholds: {"<scenario>.<metric>": {"pct", "abs"}} from large_session_scroll_noise.json
    (large_session_scroll_noise.py wrote it from control runs: one build measured again and again). {} when unread."""
    try:
        with open(path or SCROLL_NOISE_FILE) as handle:
            rules = json.load(handle).get("thresholds")
        return rules if isinstance(rules, dict) else {}
    except (OSError, ValueError, AttributeError):
        return {}


def scroll_rules_path(path: str | None = None) -> str | None:
    """The path the thresholds' control runs scrolled by ("app", "short"), as large_session_scroll_noise.py wrote it
    beside them. None when the file is unread or says none."""
    try:
        with open(path or SCROLL_NOISE_FILE) as handle:
            took = json.load(handle).get("path")
        return took if took in ("app", "short") else None
    except (OSError, ValueError, AttributeError):
        return None


def scroll_noise(sides: list, factor: float = 1.5) -> dict:
    """Thresholds from control runs (pure). `sides` is a list of {metric: [values of one build on one host]}, each of
    three or more runs. For every `<arm>.scroll_frames.<scenario>.<metric>` the noise is the widest range one build
    showed, as a share of its median and in the metric's own unit; the threshold is `factor` times each (at least
    10% and at least 1), so a head is called worse only when it is further from base than any control build was from
    itself, by half again. The arm is dropped from the name only for the arm the runs measured: the keys keep it."""
    seen: dict = {}
    for side in sides:
        for metric, values in side.items():
            values = [v for v in values if number(v) is not None]
            if ".scroll_frames." not in metric or metric.rsplit(".", 1)[-1] in SCROLL_FLAGS + SCROLL_TOLD or len(values) < 3:
                continue  # flags (a card carried, a sample that failed, the path the scroll took) and told numbers: never thresholds
            mid, wide = statistics.median(values), max(values) - min(values)
            entry = seen.setdefault(metric, {"pct": 0.0, "abs": 0.0, "runs": 0, "medians": []})
            entry["abs"] = max(entry["abs"], wide)
            entry["pct"] = max(entry["pct"], wide / abs(mid) * 100 if mid else 0.0)
            entry["runs"] += len(values)
            entry["medians"].append(round(mid, 3))
    return {metric: {"pct": round(max(STABLE_PCT, entry["pct"] * factor), 1), "abs": round(max(STABLE_ABS, entry["abs"] * factor), 3),
                     "control_range_pct": round(entry["pct"], 1), "control_range_abs": round(entry["abs"], 3),
                     "control_runs": entry["runs"], "control_medians": entry["medians"]}
            for metric, entry in sorted(seen.items())}


def scroll_gate(metrics: dict, rules: dict, rules_path: str | None = None) -> dict:
    """The scroll-frames verdict of a base-against-head run (pure). A metric with a threshold is worse when head's
    median is over base's by more than the threshold's share of base and by more than its absolute floor, with head's
    whole range past base's. A required scenario base measured and head did not is `not_measured` (never a pass); a run
    whose lane did not run on either side is `ran: False` and judges nothing. `paths`: the path each side's scroll took
    into the app, per scenario both sides measured ("app", "short", "unknown", "mixed" when a side's runs differ, None
    from a lane that did not read it); a scenario whose sides are not on one proved path is in `paths_differ`, is not
    judged, and a gated one never passes. `rules_path`: the path the thresholds' control runs took (None: they said
    none); a scenario both sides measured on another is in `thresholds_off_path` and is not judged by them (how far a
    scroll's frames move from run to run on one path says nothing of the other, and thresholds that say no path
    judge only a run that says none)."""
    names = sorted(m for m in metrics if ".scroll_frames." in m)
    ran = bool(names)
    judged, bad, missing = [], [], []
    for metric in names:
        entry, rule = metrics[metric], rules.get(metric)
        base, head = entry.get("base") or {}, entry.get("head") or {}
        arm, _, scenario, key = metric.split(".", 3)
        if base.get("n") and not head.get("n") and scenario in SCROLL_REQUIRED and key == "dropped_pct":
            missing.append(metric)
        if not rule or scenario not in SCROLL_GATED or key in SCROLL_FLAGS + SCROLL_TOLD or not base.get("n") or not head.get("n"):
            continue
        judged.append(metric)
        delta = head["median"] - base["median"]
        allowed = max(number(rule.get("abs")) or STABLE_ABS, abs(base["median"]) * (number(rule.get("pct")) or CHANGE_PCT) / 100)
        if delta > allowed and head["min"] > base["max"]:
            bad.append({"metric": metric, "base": base["median"], "head": head["median"], "allowed_over_base": round(allowed, 3),
                        "delta_pct": round(delta / abs(base["median"]) * 100, 1) if base["median"] else None})
    # A scenario that carried a hover card holds a cost a person does not pay (the lane's wheel event does not dismiss
    # a card as a real one does): every such scenario is named, and a gated one never passes.
    carried = sorted(f"{metric.rsplit('.', 1)[0]} ({side})" for metric in names if metric.endswith(".hover_card")
                     for side in ("base", "head") if ((metrics[metric].get(side) or {}).get("max") or 0) > 0)
    judged = [m for m in judged if not any(c.startswith(m.rsplit(".", 1)[0] + " ") for c in carried)]
    # A side whose main-thread sample did not add up to its window (the lane's `sample_sum`) fails: never a pass.
    sample_failed = sorted(f"{metric.rsplit('.', 1)[0]} ({side})" for metric in names if metric.endswith(".sample_failed")
                           for side in ("base", "head") if ((metrics[metric].get(side) or {}).get("max") or 0) > 0)
    # The path each side's scroll took into the app. Base and head are compared only on one proved path: a scroll
    # handed straight to the view (the short path) skips the app's local event monitors, so work the app holds back
    # while a person scrolls runs during it, and its frames are not those of a scroll that entered by `sendEvent`.
    def path_of(scenario_key: str, side: str):
        unknown = (metrics.get(scenario_key + ".input_unknown") or {}).get(side) or {}
        app = (metrics.get(scenario_key + ".input_app") or {}).get(side) or {}
        if (unknown.get("max") or 0) > 0:
            return "mixed" if app.get("n") else "unknown"
        if not app.get("n"):
            return None
        return "mixed" if app["min"] != app["max"] else "app" if app["max"] else "short"

    paths, differ = {}, []
    for scenario_key in sorted({metric.rsplit(".", 1)[0] for metric in names}):
        dropped = metrics.get(scenario_key + ".dropped_pct") or {}
        if not (dropped.get("base") or {}).get("n") or not (dropped.get("head") or {}).get("n"):
            continue  # one side did not measure it: nothing is compared, and a required one is `not_measured` above
        took = paths[scenario_key] = {side: path_of(scenario_key, side) for side in ("base", "head")}
        if not (took["base"] == took["head"] and took["base"] in ("app", "short", None)):
            differ.append(f"{scenario_key} (base {SCROLL_PATHS.get(took['base'], took['base'] or 'path not read')}, "
                          f"head {SCROLL_PATHS.get(took['head'], took['head'] or 'path not read')})")
    judged = [m for m in judged if not any(d.startswith(m.rsplit(".", 1)[0] + " ") for d in differ)]
    off_path = sorted(key for key, took in paths.items() if took["base"] == took["head"] and took["base"] != rules_path
                      and took["base"] in ("app", "short", None))
    judged = [m for m in judged if m.rsplit(".", 1)[0] not in off_path]
    sides = {side: sorted({str(took[side]) for took in paths.values()}) for side in ("base", "head")}
    bad = [b for b in bad if b["metric"] in judged]
    headline = {}
    for metric in names:
        arm, _, scenario, key = metric.split(".", 3)
        if key in ("dropped_pct", "main_ms_per_frame", "worst_ms", "stall_ms", "spare_during_scroll_stalls", "spare_during_scroll_ms",
                   "spare_before_scroll_ms_into_it"):  # the whole block, gated or told
            headline[metric] = {s: (metrics[metric].get(s) or {}).get("median") for s in ("base", "head")}
            apart = any(d.startswith(metric.rsplit(".", 1)[0] + " ") for d in differ)
            headline[metric]["gated"] = scenario in SCROLL_GATED and metric in rules and key not in SCROLL_TOLD and not apart
            if apart:
                headline[metric]["not_compared"] = True
    return {"ran": ran, "judged": len(judged), "thresholds": len(rules), "worse": sorted(bad, key=lambda r: -(r["delta_pct"] or 0)),
            "not_measured": missing, "headline": headline, "gated_scenarios": list(SCROLL_GATED), "carried_card": carried,
            "carried_card_gated": [c for c in carried if c.split(" ")[0].split(".")[2] in SCROLL_GATED], "sample_failed": sample_failed,
            "paths": sides, "paths_differ": differ, "paths_differ_gated": [d for d in differ if d.split(" ")[0].split(".")[2] in SCROLL_GATED],
            "thresholds_path": rules_path, "thresholds_off_path": off_path,
            "thresholds_off_path_gated": [key for key in off_path if key.split(".")[2] in SCROLL_GATED]}


HIGHER_IS_BETTER = ("steps_per_s", "turns_per_s")


def worse(metric: str, base: dict, head: dict) -> bool:
    """Whether head is worse than base on one metric by more than the noise floor (pure): over CHANGE_PCT of base
    and over STABLE_ABS, in the direction that is worse for this metric, with head's whole range past base's."""
    if not base.get("n") or not head.get("n"):
        return False
    up = not any(word in metric for word in HIGHER_IS_BETTER)
    delta = (head["median"] - base["median"]) if up else (base["median"] - head["median"])
    apart = (head["min"] > base["max"]) if up else (head["max"] < base["min"])
    return bool(apart and delta > STABLE_ABS and delta > abs(base["median"]) * CHANGE_PCT / 100)


def verify(summary: dict, stable: list | None, target: str | None, pr: str | None, scroll: dict | None = None,
           scroll_path: str | None = None) -> dict:
    """One pull request's verdict from a base-against-head run (pure). It passes only when the app launched and
    stayed up on both sides, the head's state was correct and no agent died, no metric known to hold still is worse on
    head, and its target metric (when the author named one) moved by more than the noise. `stable`: the metric names
    a three-run noise measurement found stable; without it only counts are judged, and the page says so."""
    metrics, runs = summary["metrics"], summary["runs"]
    judged = [m for m in metrics if ".scroll_frames." not in m and (m in set(stable) if stable else metrics[m]["kind"] == "count")]
    bad = sorted((m for m in judged if worse(m, metrics[m].get("base") or {}, metrics[m].get("head") or {})),
                 key=lambda m: -abs(metrics[m].get("delta_pct") or 0))
    lines = {}
    for name in ("state correct after bursts", "no agent died"):
        seen = [p["pass"] for r in runs if r["side"] == "head" for p in r["perfect"] if p["name"] == name]
        lines[name] = None if not seen or None in seen else all(seen)
    pair = lambda m: {s: (metrics.get(m, {}).get(s) or {}).get("median") for s in ("base", "head")}  # noqa: E731
    over = {s: sum((e.get(s) or {}).get("median") or 0 for m, e in metrics.items() if m.startswith("large.") and m.endswith(".over_100ms"))
            for s in ("base", "head")}
    out = {"pr": pr, "launch_ok": (summary.get("launch") or {}).get("launch_ok"), "crash_reports": (summary.get("launch") or {}).get("crash_reports"),
           "state_correct": lines["state correct after bursts"], "no_agent_died": lines["no agent died"],
           "stalls_over_100ms_large": over, "churn_stall_ms_per_min_large": pair("large.churn.stall_ms_per_min"),
           "conformance_diffs": {arm: pair(f"{arm}.sidebar.diff_total") for arm in ("small", "large")},
           "judged_metrics": len(judged), "judged_by": "the stable list of a three-run noise measurement" if stable else "counts only (no stable list given)",
           "worse": [{"metric": m, "base": metrics[m]["base"]["median"], "head": metrics[m]["head"]["median"], "delta_pct": metrics[m].get("delta_pct")}
                     for m in bad[:40]], "worse_total": len(bad)}
    if target:
        entry = metrics.get(target) or {}
        moved = bool(entry) and worse(target, entry.get("head") or {}, entry.get("base") or {})  # base worse than head = improved
        out["target"] = {"metric": target, "base": (entry.get("base") or {}).get("median"), "head": (entry.get("head") or {}).get("median"),
                         "delta_pct": entry.get("delta_pct"), "moved_as_claimed": moved, "found": bool(entry)}
    reasons = []
    if out["launch_ok"] is not True:
        reasons.append("the app did not launch and stay up on every arm, or macOS wrote a crash report")
    for key, text in (("state_correct", "state correct after the bursts"), ("no_agent_died", "no agent died")):
        if out[key] is False:
            reasons.append(f"{text}: FAIL on head")
        elif out[key] is None:
            reasons.append(f"{text}: not measured on head (not measured never passes)")
    if bad:
        reasons.append(f"{len(bad)} metrics worse than base beyond the noise, the largest {bad[0]}")
    # Sidebar scroll frames (large_session_lane_scroll_frames.py), against thresholds taken from control runs.
    frames = out["scroll_frames"] = scroll_gate(metrics, scroll_rules() if scroll is None else scroll,
                                                scroll_rules_path() if scroll is None else scroll_path)
    if frames["worse"]:
        first = frames["worse"][0]
        reasons.append(f"{len(frames['worse'])} sidebar scroll-frame metrics worse than base beyond the control noise, the largest "
                       f"{first['metric']} ({first['base']:g} then {first['head']:g}, allowed {first['allowed_over_base']:g} over base)")
    if frames["not_measured"]:
        reasons.append(f"sidebar scroll frames: not measured on head ({', '.join(frames['not_measured'][:3])}); not measured never passes")
    if frames["paths_differ"]:
        reasons.append(f"sidebar scroll frames: base and head did not scroll by one proved path into the app ({'; '.join(frames['paths_differ'][:3])}"
                       f"{', and ' + str(len(frames['paths_differ']) - 3) + ' more' if len(frames['paths_differ']) > 3 else ''}): a scroll handed "
                       "straight to the view skips the app's local event monitors, so the sides are not compared; not compared never passes")
    if frames["thresholds_off_path_gated"]:
        reasons.append(f"sidebar scroll frames: the thresholds are from control runs on {SCROLL_PATHS.get(frames['thresholds_path'], 'no path they name')} "
                       f"and this run's scroll took {' and '.join(SCROLL_PATHS.get(p, 'no path it read') for p in frames['paths']['head'])} "
                       f"({', '.join(frames['thresholds_off_path_gated'][:3])}): how far a scroll's frames move from run to run on one path says "
                       "nothing of the other; not judged never passes")
    if frames["carried_card_gated"]:
        reasons.append(f"sidebar scroll frames: a hover card was laid out inside a gated scenario ({', '.join(frames['carried_card_gated'][:3])}): "
                       "the row holds a cost a person does not pay and is not judged; not judged never passes")
    elif frames["ran"] and not frames["judged"] and not frames["paths_differ_gated"] and not frames["thresholds_off_path_gated"]:
        reasons.append("sidebar scroll frames ran and no threshold judged them (large_session_scroll_noise.json unread or empty)")
    if frames["sample_failed"]:
        reasons.append(f"sidebar scroll frames: the main thread's sample did not add up to its window ({', '.join(frames['sample_failed'][:3])}): "
                       "the thread read may not be the main one or the report lost samples; the side fails, its sample tables are withheld")
    if target and not out["target"]["moved_as_claimed"]:
        reasons.append(f"the target row {target} did not move by more than the noise" if out["target"]["found"] else f"no metric named {target}")
    out["verdict"] = "pass" if not reasons else "fail"
    out["reasons"] = reasons
    out["kind"] = "target moved, nothing worse" if target else "no target named: a correctness change with no regression"
    return out


def crash_reports(run: str) -> list:
    """The names of the crash reports the runner found for this run (`crash-reports.txt`), [] when none or no file."""
    try:
        with open(os.path.join(run, "crash-reports.txt")) as handle:
            return [os.path.basename(line.strip()) for line in handle if line.strip()]
    except OSError:
        return []


def launch_check(runs: list, crashes: list) -> dict:
    """Whether the built apps launched and stayed up (pure): every arm that ran reached its control socket
    (`launch_ready_s`), ended without an arm error, no run was `crashed`, and macOS wrote no crash report. A Release
    build that traps at launch fails here, whatever its Debug tests said."""
    arms = launched = alive = 0
    problems = []
    for run in runs:
        report = run.get("report") or {}
        if not report:
            problems.append(f"{run['side']} {run['n']}: no report")
        if report.get("crashed"):
            problems.append(f"{run['side']} {run['n']}: {str(report['crashed'])[:200]}")
        for name, arm in (report.get("arms") or {}).items():
            if not isinstance(arm, dict) or arm.get("not_run"):
                continue
            arms += 1
            up = number(arm.get("launch_ready_s")) is not None
            launched += up
            ended = up and not arm.get("error") and not arm.get("crashed") and bool(arm.get("relaunch") or arm.get("churn"))
            alive += ended
            if not ended:
                problems.append(f"{run['side']} {run['n']} {name}: {str(arm.get('crashed') or arm.get('error') or 'did not reach its last phase')[:200]}")
    return {"launch_ok": bool(arms) and launched == arms and alive == arms and not crashes and not problems,
            "arms": arms, "launched": launched, "alive_at_end": alive, "crash_reports": list(crashes), "problems": problems[:8]}


# ---------------------------------------------------------------- the page

def fmt(value) -> str:
    if value is None:
        return "-"
    if isinstance(value, bool):
        return "yes" if value else "no"
    if isinstance(value, (int, float)):
        return f"{value:,.2f}".rstrip("0").rstrip(".") if abs(value) < 1000 else f"{value:,.0f}"
    return html.escape(str(value))


def table(head: list, rows: list) -> str:
    return ("<table><tr>" + "".join(f"<th>{html.escape(str(h))}</th>" for h in head) + "</tr>"
            + "".join("<tr>" + "".join(f"<td>{cell}</td>" for cell in row) + "</tr>" for row in rows) + "</table>")


def side_cell(entry: dict | None) -> str:
    if not entry or not entry.get("n"):
        return "-"
    text = fmt(entry["median"])
    if entry["n"] > 1:
        text += f" <small>({fmt(entry['min'])} to {fmt(entry['max'])}, n {entry['n']})</small>"
    return text


def host_cell(state: dict | None) -> str:
    """What the Mac was doing around one run: load before and after, and the builds of others seen while it was timed."""
    if not state:
        return "-"
    load = lambda text: str(text or "?").split("load averages:")[-1].strip()  # noqa: E731
    builds = ", ".join(state.get("builds_during") or []) or "none"
    return (f"load {fmt(load(state.get('uptime_before')))} then {fmt(load(state.get('uptime_after')))}; builds during: {fmt(builds)}"
            f"<br><small>{fmt(state.get('host'))}, {fmt(state.get('memory_gib'))} GiB, macOS {fmt(state.get('macos'))}, commit {fmt(str(state.get('commit'))[:12])}</small>")


def scroll_section(runs: list) -> str:
    """The scroll-frames lane on the page: the whole block per run (every scenario, in the lane's order), then per run
    who owned each scenario's stalls, the late still per slice and the main thread's sample. "" when no run has it."""
    arms = list(dict.fromkeys(arm for r in runs for arm in (r.get("scroll") or {})))
    if not arms:
        return ""
    parts = ["<h2>Sidebar scroll frames</h2><p>Every scenario of the lane per run, in the order it ran. Dropped: the share of "
             "display refreshes the main thread did not serve. The gate judges " + ", ".join(SCROLL_GATED) + "; the others are told. "
             "A scenario after the first load window (between_ramps, ramp2) is a second ramp on an app that has been through the first. "
             "A row marked as carrying a hover card had a card shown or laid out inside it, a cost a person's wheel does not pay "
             "(a real wheel event dismisses the card): it is told and never judged. Every cell says the path its scroll took into the app: "
             "<b>app path</b>, the event sent through the application as a person's is, past the app's local event monitors (they hold "
             "background work back while a person scrolls, push the New Tab spare pool's warm back, dismiss a hover card); <b>short path</b>, "
             "an app from before that, whose debug scroll went straight to the view and skipped those monitors, so held-back work ran during "
             "it; <b>path not proved</b> when the lane could not tell. A cell with no path is from a lane that did not read it. Sides on "
             "different paths are not compared.</p>"]
    proofs = [[f"{r['side']} {r['n']}", fmt(arm), fmt(SCROLL_PATHS.get(told.get("path"), told.get("path"))),
               fmt(f"{told.get('scrolls_dispatched')} of {told.get('events')}" if told.get("events") is not None else "-"),
               fmt(told.get("interacting_after")), fmt(told.get("why")), fmt(told.get("proved_by"))]
              for r in runs for arm, told in (r.get("scroll_input") or {}).items()]
    if proofs:
        parts.append("<p>How each run's path was proved, outside every measured window:</p>"
                     + table(["run", "arm", "path", "events the app's input dispatch counted", "interactivity policy held after them", "why", "proved by"], proofs))

    def cell(row):
        if not row:
            return "-"
        if row.get("not_applicable"):
            return f"<small>{fmt(row['not_applicable'])}</small>"
        if row.get("error"):
            return f"<b class='fail'>not measured</b><br><small>{fmt(str(row['error'])[:160])}</small>"
        return (f"<b>{fmt(row.get('dropped_pct'))}%</b><br><small>main {fmt(row.get('main_ms_per_frame'))} ms a frame, worst {fmt(row.get('worst_ms'))} ms, "
                f"stalls {fmt(row.get('stalls'))} ({fmt(row.get('stall_ms'))} ms)"
                + (f"; before the sampled slice {fmt(row['unsampled_dropped_pct'])}%" if row.get("unsampled_dropped_pct") is not None else "")
                + ("" if row.get("turns_still_running") is not False else "; the chats' turns had ended") + "</small>"
                + ("<br><b class='fail'>carried a hover card</b>" if row.get("card_warning") else "")
                + (f"<br><small>{fmt(SCROLL_PATHS.get(row['path'], row['path']))}</small>" if row.get("path") else "")
                + (f"<br><b class='fail'>{fmt(row['input_warning'])}</b>" if row.get("input_warning") else ""))

    for arm in arms:
        seen = [name for r in runs for name in (r.get("scroll") or {}).get(arm, {})]
        names = [n for n in SCROLL_BLOCK if n in seen] + sorted(set(seen) - set(SCROLL_BLOCK))
        parts.append(f"<h3>{fmt(arm)} arm</h3>" + table(["scenario"] + [f"{r['side']} {r['n']}" for r in runs],
                                                       [[fmt(name) + ("" if name in SCROLL_GATED else " <small>(told)</small>")]
                                                        + [cell(((r.get("scroll") or {}).get(arm) or {}).get(name)) for r in runs] for name in names]))
        for r in runs:
            block = (r.get("scroll") or {}).get(arm) or {}
            owners = [[fmt(name), fmt(o.get("owner")), fmt(o.get("stalls")), fmt(o.get("ms")), fmt(o.get("cpu_ms")),
                       fmt(", ".join(f"{k} {v:g} ms" for k, v in (o.get("started_by") or {}).items()))]
                      for name in names for o in (block.get(name) or {}).get("stall_owners") or []]
            inner = []
            if owners:
                inner.append("<p>Who held the main thread in each scenario's stalls: the app's function it was in, how many stalls, their "
                             "ms and the CPU the main thread used in them (far under the ms: a wait), and the function that started the work.</p>"
                             + table(["scenario", "owner", "stalls", "ms", "cpu ms", "started by"], owners))
            pools = [[fmt(name), fmt(p.get("stalls")), fmt(p.get("ms")), fmt(p.get("scroll_s")),
                      fmt(f"{p['before_the_scroll']['stalls']} ({p['before_the_scroll']['ms_into_the_scroll']:g} ms into the scroll)"),
                      fmt(f"{p['during_the_scroll']['stalls']} ({p['during_the_scroll']['ms']:g} ms)"), fmt(p["during_the_scroll"].get("soonest_after_an_event_ms")),
                      fmt(p["during_the_scroll"].get("with_the_scroll_on_the_stack")), fmt(p["after_the_scroll"]["stalls"]),
                      fmt(", ".join(f"{tag} {told['stalls']} ({told['ms']:g} ms)" for tag, told in (p.get("by_tag") or {}).items())),
                      fmt(", ".join(f"{k} {v:g} ms" for k, v in (p.get("started_by") or {}).items()))]
                     for name in names for p in [(block.get(name) or {}).get("spare_pool") or {}] if p.get("stalls") and p.get("scroll_s") is not None]
            if pools:
                inner.append("<p>The New Tab spare pool's stalls placed against each scenario's scroll, by the stall journal's clock: begun before "
                             "the first scroll event (and how much of them the scroll then waited behind), during the scroll (and how soon after an "
                             "event the soonest began: on the app path every scroll pushes the pool's warm back), or after the last.</p>"
                             + table(["scenario", "pool stalls", "ms", "scroll s", "begun before the scroll", "begun during it", "soonest ms after an event",
                                      "inside a scroll event's handling", "begun after it", "journal tag", "started by"], pools)
                             + "<p>The app answers every call of the lane before the next is sent, so a scenario's first scroll event cannot land in a "
                               "block that is already running, as a hand's can.</p>")
            for name in names:
                row = block.get(name) or {}
                if row.get("slices"):
                    inner.append(f"<p>{fmt(name)} per slice" + (f" (slice {fmt(row.get('sampled_slice'))} is sampled)" if row.get("sampled_slice") else "") + ":</p>"
                                 + table(["slice", "from s", "frames", "dropped %", "main ms a frame", "worst ms", "stalls", "stall ms"],
                                         [[fmt(x.get("slice")) + (" (sampled)" if x.get("sampled") else "")]
                                          + [fmt(x.get(k)) for k in ("from_s", "frames", "dropped_pct", "main_ms_per_frame", "worst_ms", "stalls", "stall_ms")]
                                          for x in row["slices"]]))
                    cost = row.get("sampler_cost") or {}
                    if cost.get("app_stopped_ms"):
                        inner.append(f"<p>The sampled slice is not comparable with the others: the sampler stops the app for every sample. Estimated from "
                                     f"sample counts, not measured: {fmt(cost['app_stopped_ms_per_sample'][0])} to {fmt(cost['app_stopped_ms_per_sample'][1])} ms "
                                     f"of every {fmt(cost.get('ms_per_sample'))} ms, {fmt(cost['app_stopped_ms'][0])} to {fmt(cost['app_stopped_ms'][1])} ms in all "
                                     f"({fmt(cost['app_stopped_pct_of_sampled_time'][0])} to {fmt(cost['app_stopped_pct_of_sampled_time'][1])}% of the sampled time; "
                                     f"at most {fmt(cost.get('at_most_pct'))}% by the tool's own 1 ms of run time between samples).</p>")
                    elif row.get("sampled_slice"):
                        inner.append("<p>The sampled slice is not comparable with the others: the sampler stops the app for every sample (no sample was read, "
                                     "so its cost is not estimated).</p>")
                sample = row.get("main_thread_sample")
                if sample:
                    if sample.get("error"):
                        inner.append(f"<p>{fmt(name)}: the main thread's sample " + ("FAILED its side" if sample.get("failed") else "was not read")
                                     + f": {fmt(sample['error'])}</p>")
                        continue
                    total = sample.get("sum") or {}
                    inner.append(f"<p>{fmt(name)}: the main thread ({fmt(sample.get('thread'))}, chosen by "
                                 + ("its stack holding AppKit's run of the app" if sample.get("chosen_by") == "stack" else
                                    "being the first thread of the process" if sample.get("chosen_by") else "a parser before the choice was told")
                                 + f") sampled for {fmt(sample.get('sampled_ms'))} ms ({fmt(sample.get('samples'))} samples; the window "
                                 f"{fmt(total.get('window') or 'not checked')}): idle {fmt(sample.get('idle_ms'))} ms, busy {fmt(sample.get('busy_ms'))} ms"
                                 + (f" (together {fmt(total.get('idle_plus_busy_ms'))} ms against {fmt(total.get('asked_ms'))} ms asked, {fmt(total.get('off_pct'))}% off)" if total else "")
                                 + f", of the busy under a function of the app {fmt(sample.get('app_ms'))} ms."
                                 + (f" {fmt(sample['thread_warning'])}." if sample.get("thread_warning") else "") + "</p>")
                    for title, key in (("by the app's function that started the work", "by_first_app_frame"),
                                       ("by the app's function the thread was in", "by_deepest_app_frame")):
                        inner.append(table([title, "ms", "of it waiting", "% of busy"],
                                           [[fmt(x.get("frame")), fmt(x.get("ms")), fmt(x.get("waiting_ms")), fmt(x.get("pct_of_busy"))] for x in sample.get(key) or []]))
                    inner.append(table(["no frame of the app (first frames under the run loop)", "ms"],
                                       [[fmt(x.get("frame")), fmt(x.get("ms"))] for x in sample.get("no_app_frame") or []]))
            if inner:
                parts.append(f"<details><summary>{fmt(arm)}, {r['side']} {r['n']}: stall owners, slices, sample</summary>{''.join(inner)}</details>")
    return "".join(parts)


def page(summary: dict) -> str:
    meta, runs, metrics = summary.get("meta") or {}, summary["runs"], summary["metrics"]
    two = any(r["side"] == "base" for r in runs) and any(r["side"] == "head" for r in runs)
    word = {True: "PASS", False: "FAIL", None: "NOT MEASURED"}
    parts = ["<h1>Large-session check</h1>",
             f"<p>Host {fmt(meta.get('host'))}. Base <code>{fmt(meta.get('base'))}</code>, head <code>{fmt(meta.get('head'))}</code>, "
             f"harness <code>{fmt(meta.get('harness'))}</code>. {len(runs)} runs. Folder <code>{fmt(meta.get('run'))}</code>.</p>"]
    check = summary.get("verify")
    if check:
        rows = [["launched and stayed up", fmt(check["launch_ok"]) + f" (crash reports: {len(check.get('crash_reports') or [])})"],
                ["state correct", word[check["state_correct"]]], ["no agent died", word[check["no_agent_died"]]],
                ["stalls over 100 ms, large arm (base, head)", f"{fmt(check['stalls_over_100ms_large']['base'])}, {fmt(check['stalls_over_100ms_large']['head'])}"],
                ["churn stall ms per minute, large arm (base, head)", f"{fmt(check['churn_stall_ms_per_min_large']['base'])}, {fmt(check['churn_stall_ms_per_min_large']['head'])}"],
                ["sidebar conformance diffs (base, head)", "; ".join(f"{arm} {fmt(v['base'])}, {fmt(v['head'])}" for arm, v in check["conformance_diffs"].items())],
                ["worse than base beyond the noise", f"{check['worse_total']} of {check['judged_metrics']} judged ({fmt(check['judged_by'])})"]]
        frames = check.get("scroll_frames") or {}
        if frames.get("ran"):
            rows.append(["sidebar scroll frames worse beyond the control noise",
                         f"{len(frames['worse'])} of {frames['judged']} judged; not measured on head: {len(frames['not_measured'])}"])
            took = frames.get("paths") or {}
            named = lambda side: ", ".join(SCROLL_PATHS.get(p, "not read by this lane" if p == "None" else p) for p in took.get(side) or []) or "-"  # noqa: E731
            rows.append(["the path each side's scroll took into the app (base; head)", fmt(f"{named('base')}; {named('head')}")
                         + f"; the thresholds' control runs: {fmt(SCROLL_PATHS.get(frames.get('thresholds_path'), 'no path named'))}"
                         + (f"<br><b class='fail'>not compared: {fmt('; '.join(frames['paths_differ'][:4]))}</b>" if frames.get("paths_differ") else "")
                         + (f"<br><b class='fail'>not judged by thresholds from another path: {fmt(', '.join(frames['thresholds_off_path'][:4]))}</b>"
                            if frames.get("thresholds_off_path") else "")])
            order = lambda metric: (SCROLL_BLOCK.index(metric.split(".")[2]) if metric.split(".")[2] in SCROLL_BLOCK else 99, metric)  # noqa: E731
            for metric in sorted(frames.get("headline", {}), key=order):
                pair = frames["headline"][metric]
                rows.append([fmt(metric) + (" (base, head)" if pair.get("gated") else " (base, head; NOT a comparison: the sides scrolled by different paths)"
                                            if pair.get("not_compared") else " (base, head; told, not gated)"),
                             f"{fmt(pair['base'])}, {fmt(pair['head'])}"])
        else:
            rows.append(["sidebar scroll frames", "the scroll_frames lane did not run in this check"])
        if check.get("target"):
            t = check["target"]
            rows.append([f"target row {fmt(t['metric'])}", f"{fmt(t['base'])} then {fmt(t['head'])} ({fmt(t['delta_pct'])}%): moved as claimed: {fmt(t['moved_as_claimed'])}"])
        parts.append(f"<h2>Verify{' #' + fmt(check['pr']) if check.get('pr') else ''}: <b class='{check['verdict']}'>{check['verdict'].upper()}</b></h2>"
                     f"<p>{fmt(check['kind'])}." + "".join(f"<br>{fmt(r)}" for r in check["reasons"]) + "</p>" + table(["check", "result"], rows)
                     + (table(["worse on head", "base", "head", "change"], [[fmt(w["metric"]), fmt(w["base"]), fmt(w["head"]), f"{fmt(w['delta_pct'])}%"]
                                                                            for w in check["worse"]]) if check["worse"] else "")
                     + (table(["scroll frames worse on head", "base", "head", "allowed over base", "change"],
                              [[fmt(w["metric"]), fmt(w["base"]), fmt(w["head"]), fmt(w["allowed_over_base"]), f"{fmt(w['delta_pct'])}%"]
                               for w in frames["worse"]]) if frames.get("worse") else ""))
    launch = summary.get("launch") or {}
    if launch:
        parts.append(f"<p><b class='{'pass' if launch.get('launch_ok') else 'fail'}'>launch_ok: {fmt(launch.get('launch_ok'))}</b>: "
                     f"{fmt(launch.get('launched'))} of {fmt(launch.get('arms'))} arm launches came up, {fmt(launch.get('alive_at_end'))} ended alive; "
                     f"crash reports: {len(launch.get('crash_reports') or [])} {fmt(', '.join(launch.get('crash_reports') or []))}"
                     + "".join(f"<br>{fmt(p)}" for p in launch.get("problems") or []) + "</p>")
    repro = summary["repro"]
    parts.append(f"<h2>The stall of 2026-12-06</h2><p>A new agent chat tab in a workspace that is not on screen, while mock chats "
                 f"stream. On the person's session each tab stalled the main thread 715 to 1,327 ms. "
                 f"Reproduced in {repro['reproduced']} of {repro['runs']} {'base ' if two else ''}runs"
                 + (f"; not measured in {repro['not_measured']}" if repro["not_measured"] else "") + ".</p>")
    parts.append(table(["run", "stalled ms per tab (min, median, max)", "beyond the same stretch with no tab", "longest stall ms", "owners", "link-place runs per tab", "reproduced", "error"],
                       [[f"{r['side']} {r['n']}", fmt(json.dumps((r.get("repro_large") or {}).get("stalled_ms_per_tab"))),
                         fmt(json.dumps((r.get("repro_large") or {}).get("excess_ms_per_tab"))),
                         fmt((r.get("repro_large") or {}).get("longest_ms")), fmt(", ".join((r.get("repro_large") or {}).get("owners") or [])),
                         fmt(((r.get("repro_large") or {}).get("watched_owner_runs") or {}).get("AgentPaneLinkPlaces")),
                         word[r.get("reproduced")], fmt((r.get("repro_large") or {}).get("error"))] for r in runs]))
    parts.append("<h2>Runs</h2>" + table(
        ["run", "verdict", "counts over the bound", "seconds", "sizes reached", "the Mac: uptime before and after, other builds during", "reasons"],
        [[f"{r['side']} {r['n']}", f"<b class='{html.escape(str(r['verdict']))}'>{fmt(str(r['verdict']).upper())}</b>",
          f"{r['count_rows_failed']} of {r['count_rows']}", fmt(r.get("seconds")),
          fmt(", ".join(f"{k} {v.get('reached')}/{v.get('wanted')}" for k, v in (r.get("sizes") or {}).items())),
          host_cell(r.get("host_state")),
          "<br>".join(fmt(x) for x in r["reasons"]) + (f"<br>and {r['reasons_total'] - len(r['reasons'])} more" if r["reasons_total"] > len(r["reasons"]) else "")]
         for r in runs]))
    parts.append(scroll_section(runs))
    names = list(dict.fromkeys(p["name"] for r in runs for p in r["perfect"]))
    if names:
        cell = lambda r, name: next((f"<b class='{word[p['pass']].split()[0].lower()}'>{word[p['pass']]}</b><br><small>{fmt(p['detail'])}</small>"  # noqa: E731
                                     for p in r["perfect"] if p["name"] == name), "-")
        parts.append("<h2>Perfect?</h2><p>Not measured never passes.</p>"
                     + table(["line"] + [f"{r['side']} {r['n']}" for r in runs], [[fmt(name)] + [cell(r, name) for r in runs] for name in names]))
    noise = summary["noise"]
    if noise["judged"]:
        parts.append(f"<h2>Noise</h2><p>{noise['rule']}. {len(noise['stable'])} of {noise['judged']} metrics are stable enough to gate on; "
                     f"{len(noise['unstable'])} are not.</p>")
        for title, picked in (("Stable", noise["stable"]), ("Not stable", noise["unstable"])):
            rows = [[fmt(m), metrics[m]["kind"]] + [side_cell(metrics[m].get(s)) + (f" <small>spread {fmt((metrics[m].get(s) or {}).get('spread_pct'))}%</small>" if metrics[m].get(s) else "")
                                                    for s in ("base", "head") if any(r["side"] == s for r in runs)] for m in picked]
            parts.append(f"<details{' open' if title == 'Not stable' else ''}><summary>{title} ({len(rows)})</summary>"
                         + table(["metric", "kind"] + [s for s in ("base", "head") if any(r["side"] == s for r in runs)], rows) + "</details>")
    else:
        parts.append("<h2>Noise</h2><p>Not judged: a side needs three or more runs.</p>")
    if two:
        changed = summary["changed"]
        apart = scroll_gate(metrics, {})["paths_differ"]
        parts.append(f"<h2>Base against head</h2><p>{len(changed)} metrics changed by more than {CHANGE_PCT:g}% with no overlap of the two sides' ranges."
                     + (f" <b class='fail'>The scroll_frames rows of {len(apart)} scenarios are not a comparison:</b> their sides scrolled by different "
                        f"paths into the app ({fmt('; '.join(apart[:3]))}{', ...' if len(apart) > 3 else ''})." if apart else "") + "</p>"
                     + table(["metric", "kind", "base", "head", "change"],
                             [[fmt(m), metrics[m]["kind"], side_cell(metrics[m].get("base")), side_cell(metrics[m].get("head")),
                               f"{fmt(metrics[m].get('delta'))} ({fmt(metrics[m].get('delta_pct'))}%)"] for m in changed]))
    sides = [s for s in ("base", "head") if any(r["side"] == s for r in runs)]
    parts.append("<h2>Every metric</h2><details><summary>" + f"{len(metrics)} metrics</summary>"
                 + table(["metric", "kind"] + sides + (["change"] if two else []),
                         [[fmt(m), e["kind"]] + [side_cell(e.get(s)) for s in sides]
                          + ([f"{fmt(e.get('delta'))} ({fmt(e.get('delta_pct'))}%)"] if two else []) for m, e in metrics.items()]) + "</details>")
    style = ("body{font:14px/1.45 -apple-system,system-ui,sans-serif;margin:24px;max-width:1500px;color:#1d1d1f;background:#fff}"
             "table{border-collapse:collapse;margin:8px 0 18px}th,td{border:1px solid #d2d2d7;padding:4px 8px;text-align:left;vertical-align:top}"
             "th{background:#f5f5f7}small{color:#6e6e73}code{font:12px ui-monospace,Menlo,monospace}"
             ".pass{color:#1a7f37}.fail,.crashed{color:#c62828}.blind,.not,.skipped{color:#9a6700}summary{cursor:pointer;margin:6px 0}"
             "@media(prefers-color-scheme:dark){body{color:#f5f5f7;background:#1d1d1f}th{background:#2c2c2e}th,td{border-color:#48484a}"
             "small{color:#a1a1a6}.pass{color:#4cd964}.fail,.crashed{color:#ff6b6b}.blind,.not,.skipped{color:#ffd60a}}")
    return f"<!doctype html><html lang='en'><meta charset='utf-8'><title>Large-session check</title><style>{style}</style><body>{''.join(parts)}</body></html>"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--run", required=True)
    for name in ("base", "head", "harness", "host"):
        ap.add_argument(f"--{name}")
    ap.add_argument("--verify", help="a pull request number: adds its one-page verdict (head against base)")
    ap.add_argument("--target", help="the metric the pull request claims to move (a name from `metrics`)")
    ap.add_argument("--stable", help="a summary.json of a three-run noise measurement: its `noise.stable` list is what is judged")
    opts = ap.parse_args(argv)
    runs = []
    for folder in sorted(glob.glob(os.path.join(opts.run, "*-*"))):
        side, _, n = os.path.basename(folder).rpartition("-")
        if side not in ("base", "head") or not n.isdigit():
            continue
        try:
            with open(os.path.join(folder, "report.json")) as handle:
                report = json.load(handle)
        except (OSError, ValueError):
            report = {}
        runs.append({"side": side, "n": int(n), "report": report})
    runs.sort(key=lambda r: (r["n"], r["side"]))
    summary = summarize(runs, {"run": os.path.abspath(opts.run), "base": opts.base, "head": opts.head, "harness": opts.harness, "host": opts.host})
    summary["launch"] = launch_check(runs, crash_reports(opts.run))
    one = summary["launch"]
    print(f"large-session-summary: launch_ok: {str(one['launch_ok']).lower()} ({one['launched']} of {one['arms']} arm launches came up, "
          f"{one['alive_at_end']} ended alive); crash_reports: {len(one['crash_reports'])}"
          + (": " + ", ".join(one["crash_reports"][:6]) if one["crash_reports"] else ""), flush=True)
    if opts.verify or opts.target:
        stable = None
        try:
            with open(opts.stable) as handle:
                stable = (json.load(handle).get("noise") or {}).get("stable")
        except (OSError, ValueError, TypeError):
            pass
        check = summary["verify"] = verify(summary, stable, opts.target, opts.verify)
        print(f"large-session-verify: {check['verdict'].upper()}" + (f" #{opts.verify}" if opts.verify else "") + f": {check['kind']}; "
              f"worse {check['worse_total']} of {check['judged_metrics']} judged; target {json.dumps(check.get('target'))}"
              + ("; " + "; ".join(check["reasons"]) if check["reasons"] else ""), flush=True)
    with open(os.path.join(opts.run, "summary.json"), "w") as handle:
        json.dump(summary, handle, indent=1)
    with open(os.path.join(opts.run, "summary.html"), "w") as handle:
        handle.write(page(summary))
    for row in summary["runs"]:
        large = row.get("repro_large") or {}
        print(f"large-session-summary: {row['side']} {row['n']}: {str(row['verdict']).upper()}, counts over the bound "
              f"{row['count_rows_failed']} of {row['count_rows']}, stall reproduced: {row['reproduced']} "
              f"(stalled ms per tab {json.dumps(large.get('stalled_ms_per_tab'))}, owners {large.get('owners')})"
              + (f"; {row['reasons'][0]}" if row["reasons"] else ""), flush=True)
    noise = summary["noise"]
    if noise["judged"]:
        print(f"large-session-summary: noise: {len(noise['stable'])} of {noise['judged']} metrics stable ({noise['rule']})", flush=True)
    if summary["changed"]:
        print(f"large-session-summary: base against head: {len(summary['changed'])} metrics changed; the largest: "
              + "; ".join(f"{m} {summary['metrics'][m].get('delta_pct')}%" for m in summary["changed"][:8]), flush=True)
    return 0 if runs and any(r["report"] for r in runs) else 1


if __name__ == "__main__":
    sys.exit(main())
