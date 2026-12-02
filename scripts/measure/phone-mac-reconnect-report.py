#!/usr/bin/env python3
"""Phone to Mac reconnect: time-to-usable, p50 and p95 per cell, against Leo's targets.

Leo, 2026-11-30 ~05:50Z (ask-65a499bd46): "no, but this is specifically phoen to mac and back. it doesnt reconnect
fast enough, it doesnt stay healthy fast enough, it doesnt recover well enough, ..."

Part 1, reconnect time. Cells: the app back in the foreground after 5 s, 1 min, 10 min, 1 h in the background;
Wi-Fi to cellular and back; airplane mode on and off; Mac sleep/wake; a relay or hub restart. Targets: from the
background, under 1 s to cached content and under 2 s to live; a path change with no visible drop.

Inputs (any files, any order; other lines are ignored, so whole CI logs can be passed):
  PAIRCELL {..}         the link layer: scripts/measure/transport-pair-matrix.sh pairs=ios-mac (pair_matrix_ios_mac.rs);
                        resume_ms is the change's end to the first fresh record on the phone (live), ttfc_ms first content
  RESUME {..}           the simulator: ResumeFromSwitchUITests (app foreground to first terminal frame, first input)

Outputs: a markdown table (--markdown), and a JSON reading (--json, schema phone-mac-reconnect/v1) that the NOW
census source in leo-workspace (tools/now_phone_mac_reconnect_source.py) publishes as now.json `phone_mac_reconnect`.

Usage:
  phone-mac-reconnect-report.py LINES... [--markdown OUT.md] [--json OUT.json] [--rev SHA] [--command "how"]
  phone-mac-reconnect-report.py --selftest
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import re
import sys
from collections import defaultdict

SCHEMA = "phone-mac-reconnect/v1"
LINE = re.compile(r"\b(PAIRCELL|RESUME) (\{.*\})\s*$")

# Cell label, what Leo named, the target kind.
LINK_CELLS = [
    ("bg-5", "background 5 s, then foreground", "background"),
    ("bg-60", "background 1 min, then foreground", "background"),
    ("bg-600", "background 10 min, then foreground", "background"),
    ("bg-3600", "background 1 h, then foreground", "background"),
    ("wifi-cell", "Wi-Fi to cellular", "path"),
    ("cell-wifi", "cellular to Wi-Fi", "path"),
    ("handoff", "5G/LTE handoff with a 1-3 s stall", "path"),
    ("airplane", "airplane mode on 30 s, then off", "outage"),
    ("sleep", "Mac sleep 60 s, then wake", "outage"),
    ("failover", "relay (or direct path) killed", "outage"),
]
TARGET_LIVE_MS = 2000.0
TARGET_CACHED_MS = 1000.0
# "No visible drop": the phone's stale-link indicator shows after this long without a frame.
TARGET_PATH_MS = 1000.0


def pct(values: list[float], q: float) -> float | None:
    """Nearest-rank percentile (the same rule as ResumeFromSwitchUITests' summarize)."""
    if not values:
        return None
    ordered = sorted(values)
    rank = max(1, math.ceil(q * len(ordered)))
    return ordered[min(len(ordered), rank) - 1]


def parse(paths: list[str]):
    link = defaultdict(list)  # (condition, path, load, metric) -> values
    fails = defaultdict(lambda: [0, 0])  # (condition, path, load) -> [failures, runs]
    sim = defaultdict(list)  # (flow, away_s, metric) -> values
    for path in paths:
        with open(path, errors="replace") as handle:
            for raw in handle:
                match = LINE.search(raw)
                if not match:
                    continue
                try:
                    doc = json.loads(match.group(2))
                except json.JSONDecodeError:
                    continue
                if match.group(1) == "PAIRCELL":
                    if doc.get("pair") != "ios-mac":
                        continue
                    cond, way, load, metric = (str(doc.get(k)) for k in ("condition", "path", "load", "metric"))
                    value = doc.get("value")
                    if metric == "fail":
                        fails[(cond, way, load)][0] += 1 if value else 0
                        fails[(cond, way, load)][1] += 1
                    elif isinstance(value, (int, float)) and not doc.get("error"):
                        link[(cond, way, load, metric)].append(float(value))
                else:
                    for metric in ("terminal_frame", "content_wall_ms", "input_wall_ms", "terminal_key_sent"):
                        if isinstance(doc.get(metric), (int, float)):
                            sim[(str(doc.get("flow")), int(doc.get("away_s", 0)), metric)].append(float(doc[metric]))
    return link, fails, sim


def summarize(link, fails, sim) -> dict:
    cells = []
    for label, said, kind in LINK_CELLS:
        for way in ("direct", "relay"):
            for load in ("idle", "duress"):
                live = link.get((label, way, load, "resume_ms"), [])
                first = link.get((label, way, load, "ttfc_ms"), [])
                failed, runs = fails.get((label, way, load), [0, 0])
                if not live and not runs:
                    continue
                p50, p95 = pct(live, 0.5), pct(live, 0.95)
                target = TARGET_PATH_MS if kind == "path" else TARGET_LIVE_MS
                cells.append({
                    "cell": label, "what": said, "kind": kind, "path": way, "load": load,
                    "n": len(live), "fail": failed, "runs": runs,
                    "live_p50_ms": p50, "live_p95_ms": p95, "max_ms": max(live) if live else None,
                    "first_content_p50_ms": pct(first, 0.5),
                    "target_ms": target, "meets": p95 is not None and p95 < target and failed == 0,
                })
    sims = []
    for (flow, away, metric), values in sorted(sim.items()):
        sims.append({"flow": flow, "away_s": away, "metric": metric, "n": len(values),
                     "p50_ms": pct(values, 0.5), "p95_ms": pct(values, 0.95), "max_ms": max(values)})
    worst = max((c for c in cells if c["live_p95_ms"] is not None), key=lambda c: c["live_p95_ms"], default=None)
    return {"schema": SCHEMA, "cells": cells, "sim": sims,
            "worst": {k: worst[k] for k in ("cell", "path", "load", "live_p95_ms")} if worst else None,
            "meeting": sum(c["meets"] for c in cells), "measured": len(cells)}


def fmt(value) -> str:
    return "·" if value is None else f"{value:,.0f}"


def markdown(report: dict) -> str:
    out = ["## Link layer: change's end to live (first fresh record on the phone), ms", "",
           "| cell | path | load | n | p50 | p95 | max | fail | first content p50 | target p95 | meets |",
           "|---|---|---|---|---|---|---|---|---|---|---|"]
    for c in report["cells"]:
        out.append(f"| {c['what']} (`{c['cell']}`) | {c['path']} | {c['load']} | {c['n']} | {fmt(c['live_p50_ms'])} | "
                   f"{fmt(c['live_p95_ms'])} | {fmt(c['max_ms'])} | {c['fail']}/{c['runs']} | "
                   f"{fmt(c['first_content_p50_ms'])} | < {c['target_ms']:,.0f} | {'yes' if c['meets'] else 'no'} |")
    if report["sim"]:
        out += ["", "## Simulator: app foreground to usable, ms", "",
                "| flow | away | metric | n | p50 | p95 | max |", "|---|---|---|---|---|---|---|"]
        for s in report["sim"]:
            out.append(f"| {s['flow']} | {s['away_s']} s | {s['metric']} | {s['n']} | {fmt(s['p50_ms'])} | "
                       f"{fmt(s['p95_ms'])} | {fmt(s['max_ms'])} |")
    out += ["", f"{report['meeting']} of {report['measured']} link cells meet the target at p95 with no failures."]
    return "\n".join(out) + "\n"


def selftest() -> None:
    import tempfile
    lines = []
    for run in range(16):
        lines.append("PAIRCELL " + json.dumps({"pair": "ios-mac", "path": "direct", "condition": "bg-5", "load": "idle",
                                               "metric": "resume_ms", "value": 100 + run * 10, "run": run}))
        lines.append("PAIRCELL " + json.dumps({"pair": "ios-mac", "path": "direct", "condition": "bg-5", "load": "idle",
                                               "metric": "fail", "value": 0, "run": run}))
    lines.append('RESUME {"flow":"terminal","away_s":5,"terminal_frame":120.0}')
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as handle:
        handle.write("\n".join(lines) + "\n")
    report = summarize(*parse([handle.name]))
    cell = report["cells"][0]
    assert (cell["n"], cell["live_p50_ms"], cell["live_p95_ms"], cell["meets"]) == (16, 170.0, 250.0, True), cell
    assert report["sim"][0]["p50_ms"] == 120.0, report["sim"]
    assert pct([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20], 0.95) == 19
    print("selftest ok")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("lines", nargs="*")
    parser.add_argument("--markdown")
    parser.add_argument("--json")
    parser.add_argument("--rev", default="")
    parser.add_argument("--command", default="")
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args()
    if args.selftest:
        selftest()
        return 0
    report = summarize(*parse(args.lines))
    report["measured_at"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    report["rev"], report["command"] = args.rev, args.command
    text = markdown(report)
    if args.markdown:
        with open(args.markdown, "w") as handle:
            handle.write(text)
    if args.json:
        with open(args.json, "w") as handle:
            json.dump(report, handle, indent=1)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
