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
                     "sizes": report.get("sizes"), "host_state": report.get("run_here"), "warnings": [str(w)[:300] for w in (report.get("warnings") or [])[:6]]})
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


def page(summary: dict) -> str:
    meta, runs, metrics = summary.get("meta") or {}, summary["runs"], summary["metrics"]
    two = any(r["side"] == "base" for r in runs) and any(r["side"] == "head" for r in runs)
    word = {True: "PASS", False: "FAIL", None: "NOT MEASURED"}
    parts = ["<h1>Large-session check</h1>",
             f"<p>Host {fmt(meta.get('host'))}. Base <code>{fmt(meta.get('base'))}</code>, head <code>{fmt(meta.get('head'))}</code>, "
             f"harness <code>{fmt(meta.get('harness'))}</code>. {len(runs)} runs. Folder <code>{fmt(meta.get('run'))}</code>.</p>"]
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
        parts.append(f"<h2>Base against head</h2><p>{len(changed)} metrics changed by more than {CHANGE_PCT:g}% with no overlap of the two sides' ranges.</p>"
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
