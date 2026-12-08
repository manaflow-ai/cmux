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

A side that was timed beside somebody else's work on the Mac (a build, a simulator, a disk sweep: the runner's
`run_here.contaminated`) is `contaminated`. Its times, and the counts that are times in disguise (stalls, missed
frames), are left out of every median, range, noise judgment and verdict; the counts of work the app did (rows made,
bridge calls, task runs, refusals, conformance diffs) are the same on a busy Mac and are kept. A verdict that has
fewer quiet sides than were asked for says "not enough quiet sides", never pass or fail.

Sides are compared only when they were timed on the same session: each side's report says how many workspaces the app
listed after the seed and how many fixture steps failed, and a run whose sides differ in that count is void ("the
sides are not the same session"): no row is called changed and the verdict is neither pass nor fail.
"""

from __future__ import annotations

import argparse, glob, html, json, os, statistics, sys

STABLE_PCT = 10.0  # a stable metric's values lie within this share of their median
STABLE_ABS = 1.0   # or this close to each other (medians under 10: a count of 0, 1, 2)
CHANGE_PCT = 10.0  # base against head: less than this is no change, whatever the spread
MEASURED = ("pass", "fail")
COUNT_WORDS = ("counts.", "main_task_runs", "over_100ms", "over_250ms", "refusals", "stalls", "watched.", "frames_missed")
# The counts of work the app did: the same whatever else ran on the Mac, so they hold on a contaminated side. A stall
# or a missed frame is counted too, but it counts what the Mac's clock did: void beside somebody else's work.
LOAD_PROOF_WORDS = ("counts.", "main_task_runs", "refusals", "watched.", ".sidebar.", ".sidebar_relaunch.")
# The report's pass lines that are read off a clock: void on a contaminated side.
TIMED_LINES = ("action chrome in the next frame", "zero stalls over 100 ms during bursts",
               "content ready within 10% of the competitor under the same pressure")
NOT_ENOUGH = "not enough quiet sides"
NOT_SAME_STATE = "void: the sides are not the same session"
NOT_AS_LABELLED = "void: a side did not run with the switches it is labelled with"


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def kind_of(metric: str) -> str:
    """`count` or `time` (pure)."""
    return "count" if any(word in metric for word in COUNT_WORDS) else "time"


def holds_under_load(metric: str) -> bool:
    """Whether a metric is a count of work the app did, which a busy Mac does not change (pure)."""
    return any(word in metric for word in LOAD_PROOF_WORDS)


def load_average(text) -> list | None:
    """[1, 5, 15 minute load average] of an `uptime` line, None when it has none (pure)."""
    import re
    found = re.search(r"load averages?:\s*(\d+[.,]\d+),?\s+(\d+[.,]\d+),?\s+(\d+[.,]\d+)", str(text or ""))
    return [float(value.replace(",", ".")) for value in found.groups()] if found else None


def contamination(state: dict | None) -> dict:
    """What the runner recorded about the Mac around one side, as the summary uses it (pure): {"contaminated": True,
    False or None (no record), "why", "build_lines", "load_lines", "looks", "load_before", "load_after", "tries",
    "voided_tries"}. A record from before the runner voided sides has no verdict of its own: two or more build
    lines seen while it was timed make it contaminated (one line is one tool in one look, which the runner's own rule
    lets pass; that runner did not tell the suite's own cargo build from others')."""
    if not isinstance(state, dict) or not state:
        return {"contaminated": None, "why": "the runner left no record of the Mac for this side", "build_lines": None, "load_lines": None,
                "looks": None, "load_before": None, "load_after": None, "tries": None, "voided_tries": 0}
    builds = number(state.get("build_lines_during"))
    if builds is None:
        builds = number(state.get("build_samples_during")) or 0
    out = {"build_lines": int(builds), "load_lines": state.get("load_lines_during"), "looks": state.get("looks"),
           "load_before": state.get("load_before") or load_average(state.get("uptime_before")),
           "load_after": state.get("load_after") or load_average(state.get("uptime_after")),
           "tries": state.get("try"), "voided_tries": len(state.get("voided_tries") or []), "loaded_ok": bool(state.get("loaded_ok"))}
    if isinstance(state.get("contaminated"), bool):
        out["contaminated"], out["why"] = state["contaminated"], state.get("contaminated_why")
    else:
        out["contaminated"] = builds >= 2
        out["why"] = (f"{int(builds)} build lines while it was timed ({', '.join(state.get('builds_during') or []) or '?'}); "
                      "measured by a runner from before sides were voided" if builds >= 2 else None)
    return out


def seed_state(report: dict) -> dict:
    """The session each arm of one side was timed on (pure): {arm: {"workspaces": N, "wanted": N, "seed_failed": N,
    "first_failure": text}}. `workspaces` is what the app itself listed after the seed; `seed_failed` the fixture
    steps the seeder said failed (each left a workspace outside its group, or none at all)."""
    out = {}
    for name, arm in (report.get("arms") or {}).items():
        seed = arm.get("seed") if isinstance(arm, dict) else None
        if not isinstance(seed, dict):
            continue
        mock = seed.get("mock") or {}
        out[name] = {"workspaces": seed.get("workspaces"), "wanted": arm.get("workspaces_wanted"), "seed_failed": mock.get("failed"),
                     "first_failure": str(mock.get("firstFailure"))[:200] if mock.get("firstFailure") else None}
    return out


def same_state(rows: list) -> dict:
    """Whether every side was timed on the same session (pure). Per arm, the workspace count of each side that has
    one; an arm whose sides differ makes the run's sides not comparable: a row that counts work per workspace, a list
    that is fifteen rows longer, a group that exists twice are other sessions, not noise. {"same": True | False | None
    (fewer than two sides with a count), "arms": {arm: {"counts": {"base 1": N, ...}, "seed_failed": {...}, "same":
    bool}}, "why": text when not the same}."""
    arms: dict = {}
    for row in rows:
        for arm, state in (row.get("state") or {}).items():
            if state.get("workspaces") is None:
                continue
            entry = arms.setdefault(arm, {"counts": {}, "seed_failed": {}})
            entry["counts"][f"{row['side']} {row['n']}"] = state["workspaces"]
            if state.get("seed_failed"):
                entry["seed_failed"][f"{row['side']} {row['n']}"] = state["seed_failed"]
    why = []
    for arm, entry in arms.items():
        entry["same"] = len(set(entry["counts"].values())) <= 1
        if not entry["same"]:
            why.append(f"{arm}: " + ", ".join(f"{side} {count}" for side, count in entry["counts"].items()) + " workspaces")
    compared = [entry for entry in arms.values() if len(entry["counts"]) >= 2]
    return {"same": None if not compared else all(entry["same"] for entry in compared), "arms": arms, "why": "; ".join(why) or None}


def side_switches(report: dict, record: dict | None) -> dict:
    """The switches one side's app was started with (pure): {"asked": {NAME: VALUE} (the runner's record, else the
    suite's own), "pair": "switch" | "commits" | None, "app": path, "in_app": True | False | None, "wrong": [text]}.
    `in_app` is what the running app's own environment said at each launch of the side: True when every launch had
    every switch as asked, False when one did not, or when switches were asked and the suite wrote down no launch at
    all (a suite from before --app-env takes the argument and does nothing with it), None when the system did not
    give the environment."""
    record = record if isinstance(record, dict) else {}
    asked = record.get("env") if isinstance(record.get("env"), dict) else None
    if asked is None:
        asked = report.get("app_env") if isinstance(report.get("app_env"), dict) else {}
    launches = [seen for arm in (report.get("arms") or {}).values() if isinstance(arm, dict)
                for seen in (arm.get("app_env") or {}).values() if isinstance(seen, dict)]
    wrong = [text for seen in launches for text in seen.get("wrong") or []]
    if not asked:
        in_app = None
    elif not report:
        in_app = None  # the side has no report: nothing ran to be asked
    elif not launches or any(seen.get("ok") is False for seen in launches) or any((seen.get("asked") or {}) != asked for seen in launches):
        in_app = False
        if not launches:
            wrong = ["the suite wrote down no launch with these switches: it did not set them"]
        elif not wrong:
            wrong = ["the suite started the app with other switches than this side's"]
    elif all(seen.get("ok") is True for seen in launches):
        in_app = True
    else:
        in_app = None
    return {"asked": dict(asked), "pair": record.get("pair"), "app": record.get("app"), "in_app": in_app, "wrong": wrong[:4]}


def env_words(env: dict) -> str:
    return " ".join(f"{name}={value}" for name, value in sorted((env or {}).items())) or "(none)"


def switch_pair(rows: list) -> dict:
    """What kind of pair the runs are (pure). {"kind": "switch" (one app, two sides that differ only in the
    environment the app is started with: the same binary on both sides), "commits" (two commits or two apps) or
    "alone" (one side), "base": {...}, "head": {...} (each side's switches), "differs": {NAME: {"base": V, "head": V}}
    (None: the side did not set it, so it ran with the build's default), "one_sided": [NAME], "as_labelled": True |
    False | None (every launch of every side had its switches in the running app; None: not read), "why": text}."""
    sides = {side: [r for r in rows if r["side"] == side] for side in ("base", "head")}
    if not sides["base"] or not sides["head"]:
        return {"kind": "alone", "base": {}, "head": {}, "differs": {}, "one_sided": [], "as_labelled": None, "why": None}
    switches = {side: [r.get("switches") or {} for r in sides[side]] for side in sides}
    env = {side: (switches[side][0].get("asked") or {}) for side in sides}
    why = []
    for side in sides:
        if any((s.get("asked") or {}) != env[side] for s in switches[side]):
            why.append(f"the {side} runs were not all started with the same switches")
        for row, s in zip(sides[side], switches[side]):
            if s.get("in_app") is False:
                why.append(f"{side} {row['n']}: " + "; ".join(s.get("wrong") or ["not as asked"]))
    names = sorted(set(env["base"]) | set(env["head"]))
    differs = {name: {"base": env["base"].get(name), "head": env["head"].get(name)} for name in names if env["base"].get(name) != env["head"].get(name)}
    every = [s for side in sides for s in switches[side]]
    kind = "switch" if every and all(s.get("pair") == "switch" for s in every) else "commits"
    read = [s.get("in_app") for s in every if s.get("asked")]
    as_labelled = False if why else (None if not read or any(v is None for v in read) else True)
    return {"kind": kind, "base": env["base"], "head": env["head"], "differs": differs,
            "one_sided": [name for name in names if (name in env["base"]) != (name in env["head"])],
            "as_labelled": as_labelled, "why": "; ".join(why)[:600] or None}


def pair_words(pair: dict) -> str:
    """A switch pair in one line: `one app, base A=0 | head A=1; the sides differ in A`."""
    line = f"one app, base {env_words(pair.get('base'))} | head {env_words(pair.get('head'))}; the sides differ in {', '.join(pair.get('differs') or {}) or 'nothing'}"
    if pair.get("one_sided"):
        line += f"; set on one side only (the other ran with the build's default): {', '.join(pair['one_sided'])}"
    line += {True: "; read back from the running app on every launch", None: "; not read back from the running app",
             False: f"; NOT as labelled: {pair.get('why')}"}[pair.get("as_labelled")]
    return line


def state_words(state: dict) -> str:
    """One side's sessions in words: `large 1516 of 1500 workspaces (15 seed steps failed)`."""
    return "; ".join(f"{arm} {fmt_count(s.get('workspaces'))} of {fmt_count(s.get('wanted'))} workspaces"
                     + (f" ({s['seed_failed']} seed steps failed)" if s.get("seed_failed") else "") for arm, s in state.items()) or "not recorded"


def fmt_count(value) -> str:
    return "?" if value is None else str(value)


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
    rows, sides, left_out = [], {}, {}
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
                     "sizes": report.get("sizes"), "host_state": report.get("run_here") or run.get("side_record"),
                     "state": seed_state(report), "switches": side_switches(report, report.get("run_here") or run.get("side_record")),
                     "warnings": [str(w)[:300] for w in (report.get("warnings") or [])[:6]]})
        state = contamination(rows[-1]["host_state"])
        rows[-1]["contaminated"], rows[-1]["contamination"], rows[-1]["has_report"] = state["contaminated"], state, bool(report)
        if state["contaminated"]:
            for line in rows[-1]["perfect"]:
                line["void"] = line["name"] in TIMED_LINES
        # A metric of a row that ran is a number whatever the verdict said about another row; a run with no arms
        # (skipped, crashed) has none. A contaminated side gives its counts of work and no time.
        for metric, value in flatten(report).items():
            if state["contaminated"] and not holds_under_load(metric):
                left_out.setdefault(run["side"], {}).setdefault(metric, 0)
                left_out[run["side"]][metric] += 1
                continue
            sides.setdefault(run["side"], {}).setdefault(metric, []).append(value)
        rows[-1]["measured"] = measured
    metrics = {}
    ran_sides = [side for side in ("base", "head") if any(r["side"] == side for r in rows)]
    for metric in sorted({m for side in list(sides.values()) + list(left_out.values()) for m in side}):
        entry = {"kind": kind_of(metric), "holds_under_load": holds_under_load(metric)}
        for side in ran_sides:
            entry[side] = spread((sides.get(side) or {}).get(metric) or [])
            if (left_out.get(side) or {}).get(metric):
                entry[side]["left_out_contaminated"] = left_out[side][metric]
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
    shown = [r for r in rows if r["side"] == "base" or len(ran) == 1]
    reproduced = [r["reproduced"] for r in shown if not r["contaminated"]]  # a stall beside a build is no repro
    out["repro"] = {"runs": len(reproduced), "reproduced": sum(1 for r in reproduced if r is True),
                    "not_measured": sum(1 for r in reproduced if r is None),
                    "left_out_contaminated": len(shown) - len(reproduced)}
    out["sides"] = quiet_sides(rows)
    # Sides that were not timed on the same session are not compared: no row is called changed, and what would have
    # been is kept apart under its own name.
    out["state"] = same_state(rows)
    if out["state"]["same"] is False:
        out["changed_were_the_sides_the_same"], out["changed"] = out["changed"], []
    # A switch pair is the same binary on both sides: the comparison is the switch's alone, if each side ran with the
    # switches it is labelled with. One that did not is no side of this pair.
    out["pair"] = switch_pair(rows)
    if out["pair"]["as_labelled"] is False and out["changed"]:
        out["changed_were_the_sides_as_labelled"], out["changed"] = out["changed"], []
    return out


def quiet_sides(rows: list) -> dict:
    """Per side: how many runs were asked for, how many of them are quiet (a report, and not contaminated), and which
    were not (pure). {side: {"asked", "quiet", "contaminated": [n, ...], "no_report": [n, ...], "not_recorded": [n, ...]}}.
    A side the runner left no record for counts as quiet and is named in `not_recorded`."""
    out: dict = {}
    for row in rows:
        entry = out.setdefault(row["side"], {"asked": 0, "quiet": 0, "contaminated": [], "no_report": [], "not_recorded": []})
        entry["asked"] += 1
        if row.get("contaminated"):
            entry["contaminated"].append(row["n"])
        elif not row.get("has_report", True):
            entry["no_report"].append(row["n"])
        else:
            entry["quiet"] += 1
            if row.get("contaminated") is None:
                entry["not_recorded"].append(row["n"])
    return out


def quiet_words(sides: dict) -> str:
    """One sentence a person reads: the quiet sides of the asked ones, and what was left out (pure)."""
    parts = []
    for side, entry in sides.items():
        text = f"{side}: {entry['quiet']} quiet of {entry['asked']} asked"
        if entry["contaminated"]:
            text += f" (contaminated: run {', '.join(str(n) for n in entry['contaminated'])})"
        if entry["no_report"]:
            text += f" (no report: run {', '.join(str(n) for n in entry['no_report'])})"
        parts.append(text)
    dirty = any(entry["contaminated"] for entry in sides.values())
    return "; ".join(parts) + ((". A contaminated side was timed beside somebody else's work on the Mac: its times are left out of every "
                                "median, range, noise judgment and verdict here; its counts of work are kept") if dirty else "")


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


def verify(summary: dict, stable: list | None, target: str | None, pr: str | None) -> dict:
    """One pull request's verdict from a base-against-head run (pure). It passes only when the app launched and
    stayed up on both sides, the head's state was correct and no agent died, no metric known to hold still is worse on
    head, and its target metric (when the author named one) moved by more than the noise. `stable`: the metric names
    a three-run noise measurement found stable; without it only counts are judged, and the page says so."""
    metrics, runs = summary["metrics"], summary["runs"]
    judged = [m for m in metrics if (m in set(stable) if stable else metrics[m]["kind"] == "count")]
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
    if target and not out["target"]["moved_as_claimed"]:
        reasons.append(f"the target row {target} did not move by more than the noise" if out["target"]["found"] else f"no metric named {target}")
    out["verdict"] = "pass" if not reasons else "fail"
    out["reasons"] = reasons
    out["kind"] = "target moved, nothing worse" if target else "no target named: a correctness change with no regression"
    # Fewer quiet sides than were asked for: what is left cannot carry a verdict either way. One thing still fails:
    # a crash report, which no amount of somebody else's work on the Mac writes.
    short = {side: entry for side, entry in (summary.get("sides") or {}).items() if entry["quiet"] < entry["asked"]}
    out["quiet_sides"] = {side: {"quiet": entry["quiet"], "asked": entry["asked"]} for side, entry in (summary.get("sides") or {}).items()}
    if short:
        missing = [f"{side}: {entry['quiet']} quiet of {entry['asked']} asked"
                   + (f", run {', '.join(str(n) for n in entry['contaminated'])} timed beside somebody else's work" if entry["contaminated"] else "")
                   + (f", run {', '.join(str(n) for n in entry['no_report'])} left no report" if entry["no_report"] else "")
                   for side, entry in short.items()]
        out["verdict_without_the_rule"] = out["verdict"]
        if out["crash_reports"]:
            out["reasons"] = reasons + [f"{NOT_ENOUGH} for the times ({text})" for text in missing]
        else:
            out["verdict"] = NOT_ENOUGH
            out["reasons"] = missing + [f"seen on what was measured, no verdict: {reason}" for reason in reasons]
    # Sides timed on sessions of different sizes are never compared: no verdict either way (a crash report still
    # fails: no difference of a few workspaces writes one).
    state = summary.get("state") or {}
    out["same_state"] = state.get("same")
    if state.get("same") is False:
        out.setdefault("verdict_without_the_rule", out["verdict"])
        if out["crash_reports"]:
            out["reasons"] = out["reasons"] + [f"{NOT_SAME_STATE} ({state.get('why')})"]
        else:
            out["reasons"] = [str(state.get("why"))] + [r if r.startswith("seen on what was measured") else f"seen on what was measured, no verdict: {r}"
                                                         for r in out["reasons"]]
            out["verdict"] = NOT_SAME_STATE
    pair = summary.get("pair") or {}
    out["pair"] = pair.get("kind")
    if pair.get("as_labelled") is False:
        out["reasons"] = out["reasons"] + [f"{NOT_AS_LABELLED} ({pair.get('why')})"]
        if not out.get("crash_reports"):
            out["verdict"] = NOT_AS_LABELLED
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
    others = ", ".join(f"{name} ({value.get('looks')} looks, up to {fmt(value.get('max_cpu_pct'))}%)" for name, value in (state.get("load_during") or {}).items())
    return (f"load {fmt(load(state.get('uptime_before')))} then {fmt(load(state.get('uptime_after')))}; builds during: {fmt(builds)}"
            + (f"; other busy processes: {fmt(others)}" if others else "")
            + f"<br><small>{fmt(state.get('host'))}, {fmt(state.get('memory_gib'))} GiB, macOS {fmt(state.get('macos'))}, commit {fmt(str(state.get('commit'))[:12])}</small>")


def quiet_cell(row: dict) -> str:
    """Whether one side was quiet: the word, the build and load lines, the load average at its start and end, the tries."""
    state = row.get("contamination") or {}
    word = {True: "<b class='fail'>CONTAMINATED</b>", False: "<b class='pass'>quiet</b>", None: "<b class='not'>not recorded</b>"}[row.get("contaminated")]
    one = lambda load: fmt(load[0]) if isinstance(load, list) and load else "-"  # noqa: E731
    text = (f"{word}<br>build lines {fmt(state.get('build_lines'))}, other load lines {fmt(state.get('load_lines'))}, looks {fmt(state.get('looks'))}"
            f"<br>load average {one(state.get('load_before'))} at the start, {one(state.get('load_after'))} at the end")
    if state.get("voided_tries"):
        text += f"<br>try {fmt(state.get('tries'))}: {state['voided_tries']} earlier tries were stopped"
    if state.get("why"):
        text += f"<br><small>{fmt(state['why'])}</small>"
    return text


def page(summary: dict) -> str:
    meta, runs, metrics = summary.get("meta") or {}, summary["runs"], summary["metrics"]
    two = any(r["side"] == "base" for r in runs) and any(r["side"] == "head" for r in runs)
    word = {True: "PASS", False: "FAIL", None: "NOT MEASURED"}
    parts = ["<h1>Large-session check</h1>",
             f"<p>Host {fmt(meta.get('host'))}. Base <code>{fmt(meta.get('base'))}</code>, head <code>{fmt(meta.get('head'))}</code>, "
             f"harness <code>{fmt(meta.get('harness'))}</code>. {len(runs)} runs. Folder <code>{fmt(meta.get('run'))}</code>.</p>"]
    if summary.get("sides"):
        parts.append(f"<p><b>Quiet sides.</b> {fmt(quiet_words(summary['sides']))}.</p>")
    state = summary.get("state") or {}
    if state.get("same") is False:
        parts.append(f"<p><b class='fail'>VOID: the sides were not timed on the same session.</b> {fmt(state.get('why'))}. "
                     "Nothing below compares one side with another; each side's own numbers stand.</p>")
    elif state.get("same"):
        parts.append("<p><b>Same session on every side.</b> " + fmt("; ".join(f"{arm}: {next(iter(e['counts'].values()))} workspaces"
                                                                              for arm, e in state["arms"].items() if e["counts"])) + ".</p>")
    pair = summary.get("pair") or {}
    if pair.get("kind") == "switch":
        mark = "<b class='fail'>VOID: a side did not run with the switches it is labelled with.</b> " if pair.get("as_labelled") is False else ""
        parts.append(f"<p>{mark}<b>Switch pair.</b> The same app on both sides (one bundle, one binary): the sides differ only in the "
                     f"environment the app was started with. {fmt(pair_words(pair))}.</p>"
                     + table(["switch", "base", "head"], [[fmt(name), fmt("not set (the build's default)" if v["base"] is None else v["base"]),
                                                           fmt("not set (the build's default)" if v["head"] is None else v["head"])]
                                                          for name, v in (pair.get("differs") or {}).items()]))
    elif pair.get("base") or pair.get("head"):
        parts.append(f"<p><b>Environment per side</b> (not a switch pair: the sides are two commits or two apps, so they differ in more than "
                     f"this). Base {fmt(env_words(pair.get('base')))}; head {fmt(env_words(pair.get('head')))}."
                     + (f" <b class='fail'>Not as labelled: {fmt(pair.get('why'))}</b>" if pair.get("as_labelled") is False else "") + "</p>")
    check = summary.get("verify")
    if check:
        rows = [["launched and stayed up", fmt(check["launch_ok"]) + f" (crash reports: {len(check.get('crash_reports') or [])})"],
                ["state correct", word[check["state_correct"]]], ["no agent died", word[check["no_agent_died"]]],
                ["stalls over 100 ms, large arm (base, head)", f"{fmt(check['stalls_over_100ms_large']['base'])}, {fmt(check['stalls_over_100ms_large']['head'])}"],
                ["churn stall ms per minute, large arm (base, head)", f"{fmt(check['churn_stall_ms_per_min_large']['base'])}, {fmt(check['churn_stall_ms_per_min_large']['head'])}"],
                ["sidebar conformance diffs (base, head)", "; ".join(f"{arm} {fmt(v['base'])}, {fmt(v['head'])}" for arm, v in check["conformance_diffs"].items())],
                ["worse than base beyond the noise", f"{check['worse_total']} of {check['judged_metrics']} judged ({fmt(check['judged_by'])})"]]
        if check.get("target"):
            t = check["target"]
            rows.append([f"target row {fmt(t['metric'])}", f"{fmt(t['base'])} then {fmt(t['head'])} ({fmt(t['delta_pct'])}%): moved as claimed: {fmt(t['moved_as_claimed'])}"])
        parts.append(f"<h2>Verify{' #' + fmt(check['pr']) if check.get('pr') else ''}: <b class='{check['verdict'].split()[0]}'>{check['verdict'].upper()}</b></h2>"
                     f"<p>{fmt(check['kind'])}." + "".join(f"<br>{fmt(r)}" for r in check["reasons"]) + "</p>" + table(["check", "result"], rows)
                     + (table(["worse on head", "base", "head", "change"], [[fmt(w["metric"]), fmt(w["base"]), fmt(w["head"]), f"{fmt(w['delta_pct'])}%"]
                                                                            for w in check["worse"]]) if check["worse"] else ""))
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
        ["run", "verdict (counts)", "quiet or contaminated (times)", "the session it was timed on", "counts over the bound", "seconds", "sizes reached", "the Mac: uptime before and after, other builds during", "reasons"],
        [[f"{r['side']} {r['n']}", f"<b class='{html.escape(str(r['verdict']))}'>{fmt(str(r['verdict']).upper())}</b>", quiet_cell(r),
          fmt(state_words(r.get("state") or {})), f"{r['count_rows_failed']} of {r['count_rows']}", fmt(r.get("seconds")),
          fmt(", ".join(f"{k} {v.get('reached')}/{v.get('wanted')}" for k, v in (r.get("sizes") or {}).items())),
          host_cell(r.get("host_state")),
          "<br>".join(fmt(x) for x in r["reasons"]) + (f"<br>and {r['reasons_total'] - len(r['reasons'])} more" if r["reasons_total"] > len(r["reasons"]) else "")]
         for r in runs]))
    names = list(dict.fromkeys(p["name"] for r in runs for p in r["perfect"]))
    if names:
        cell = lambda r, name: next((("<b class='not'>VOID</b><br><small>a time, on a contaminated side</small>" if p.get("void") else  # noqa: E731
                                      f"<b class='{word[p['pass']].split()[0].lower()}'>{word[p['pass']]}</b><br><small>{fmt(p['detail'])}</small>")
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
        parts.append("<h2>Base against head</h2>" + ("<p><b class='fail'>VOID</b>: the sides were not timed on the same session; no row is compared.</p>"
                                                     if state.get("same") is False else "")
                     + f"<p>{len(changed)} metrics changed by more than {CHANGE_PCT:g}% with no overlap of the two sides' ranges.</p>"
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
        try:
            with open(os.path.join(folder, "side.json")) as handle:
                record = json.load(handle)
        except (OSError, ValueError):
            record = None
        runs.append({"side": side, "n": int(n), "report": report, "side_record": record})
    runs.sort(key=lambda r: (r["n"], r["side"]))
    summary = summarize(runs, {"run": os.path.abspath(opts.run), "base": opts.base, "head": opts.head, "harness": opts.harness, "host": opts.host})
    summary["launch"] = launch_check(runs, crash_reports(opts.run))
    one = summary["launch"]
    print(f"large-session-summary: launch_ok: {str(one['launch_ok']).lower()} ({one['launched']} of {one['arms']} arm launches came up, "
          f"{one['alive_at_end']} ended alive); crash_reports: {len(one['crash_reports'])}"
          + (": " + ", ".join(one["crash_reports"][:6]) if one["crash_reports"] else ""), flush=True)
    if summary["sides"]:
        print(f"large-session-summary: quiet sides: {quiet_words(summary['sides'])}", flush=True)
    if summary["state"]["same"] is False:
        print(f"large-session-summary: VOID: the sides were not timed on the same session ({summary['state']['why']}): nothing is compared", flush=True)
    if summary["pair"]["kind"] == "switch":
        print(f"large-session-summary: {'VOID: ' if summary['pair']['as_labelled'] is False else ''}SWITCH PAIR: {pair_words(summary['pair'])}", flush=True)
    elif summary["pair"]["base"] or summary["pair"]["head"]:
        print(f"large-session-summary: environment per side (two commits or two apps: not a switch pair): base {env_words(summary['pair']['base'])} | "
              f"head {env_words(summary['pair']['head'])}" + (f"; NOT as labelled: {summary['pair']['why']}" if summary["pair"]["as_labelled"] is False else ""), flush=True)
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
        state = row.get("contamination") or {}
        print(f"large-session-summary: {row['side']} {row['n']}: {'CONTAMINATED' if row.get('contaminated') else 'quiet' if row.get('contaminated') is False else 'not recorded'}"
              f" (build lines {state.get('build_lines')}, other load lines {state.get('load_lines')}, load average {(state.get('load_before') or ['?'])[0]} then "
              f"{(state.get('load_after') or ['?'])[0]}" + (f"; {state['why']}" if state.get("why") else "") + ")", flush=True)
        if row.get("state"):
            print(f"large-session-summary: {row['side']} {row['n']}: session: {state_words(row['state'])}", flush=True)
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
