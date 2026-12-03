#!/usr/bin/env python3
"""The perf cron's cef-resize part (split-spring-terminal.py --suite=cef-resize): late frames and the frame's commit
time while panes and the window resize beside a Chromium page, as perf-cron rows.

Leo, 2026-11-19: "a lot of this is just applying things properly and having those measurements in so that we're aware
of things". cef-resize-sync-bench.py measured a hosted page's resize wait only in hand runs, which nothing stored.

This runs that bench's `light` command on the cron's app: pane-perf-terminal.py --browser (the top-left pane is a
Chromium page), layouts 1x2 and 4x2, actions `drag` (a pane divider dragged out and back, one event per 120 Hz frame)
and `window` (Window > Zoom and back, the window's own animated resize). It runs the build with in-tree pages on (the
default from cmux#72530 until it went back off on 2026-12-02, so these rows now measure a mode the build does not ship
by default), and asks for them (`--in-tree`, on unless a caller names another mode, so on every
cron route; perf-cron.py's part args also name `--in-tree=on`): a run whose app reports another mode (an engine before
fork API 39, x86_64 included, keeps layer-hosted child windows) gives no rows and fails. Rows from before cmux#72530
measured layer-hosted child windows, where no resize waits on the page (CEFLayerHosting's defaults; the
browserResize.layerHosting and .syncDeadline tunables that cef-resize-sync-bench.py's modes set are gone, and the app
refuses them as unknown keys); the rows' part_config carries the mode the report names (perf-cron.py part_rows_named),
so in-tree rows rebase instead of being compared with layer-hosted ones. In tree a page's resize holds the window's
commit for the page's frame (CEFInTreeHosting.fenceTimeoutMs): at most half a display frame for a resize inside the
window (a divider drag), and at most one display frame, rounded up to whole ms and at least 8 ms, for the window's own
resize, so the window and the page take the new size in one frame. report.json and each of its rows name the mode the
app reported (`in_tree`, pane-perf-terminal.py's read of `debug.cef`). Per layout and action it writes report.json's
`rows` (perf-cron.py's budgets kind):
- cef_resize.<action>.<layout>.missed: display frames missed during the resize (median of the rounds), budget 0:
  plans/cmux-next/cef-layer-hosting-DESIGN.md "Live resize": "Every motion frame must show the page at that frame's
  size, in the same CA transaction as the pane";
- cef_resize.<action>.<layout>.commit_p95_ms: the p95 Core Animation commit while the resize runs (it holds the
  page's resize wait), budget that wait's cap: half a display frame (4.17 ms at 120 Hz), as the same design doc caps a
  page's resize wait (CEFResizeSyncDeadline) since cmux's own frame work keeps the rest of the frame; in tree, the
  window's own resize (window-zoom, window-unzoom) one display frame, rounded up and at least 8 ms (9 ms at 120 Hz).
A layout and action the bench left no number for gets no row, and the report is incomplete. `window` gives two rows
per layout, window-zoom and window-unzoom; 1x2 has no divider to drag, so drag runs on 4x2 only. A window that was not
key when the bench started keeps its row names, with window_inactive true on the row.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import in_tree_mode  # noqa: E402  the page mode the part asks for and reads back
ROOT = os.path.dirname(os.path.dirname(HERE))
LAYOUTS = "1x2,4x2"
ACTIONS = "drag,window"
DEFAULT_REFRESH_MS = 1000 / 120  # the cron's virtual display (perf-cron.py VDISPLAY_HZ)
COMMIT_FLOOR_MS = 0.5
MISSED_FLOOR = 0.5  # perf-cron.py COUNT_FLOOR: one whole frame regresses
# The rows the bench gives: pane-perf-terminal.py splits `window` into Zoom and its way back, and 1x2's one column has
# no vertical divider to drag ("not applicable", step 5574ba49fb74 on 2026-11-19).
EXPECTED = (("drag", "4x2"), ("window-zoom", "1x2"), ("window-unzoom", "1x2"), ("window-zoom", "4x2"),
            ("window-unzoom", "4x2"))
INACTIVE = "-inactive"  # pane-perf-terminal.py's layout suffix when the window was not key at the start


def commit_budget(action: str, refresh_ms: float, mode) -> float:
    """A commit row's budget, the cap of the page's resize wait (pure): half a display frame; in tree, a resize of the
    window itself waits up to one display frame, rounded up to whole ms and at least 8 ms
    (CEFInTreeHosting.fenceTimeoutMs)."""
    if mode == "on" and action.startswith("window"):
        return float(max(8, math.ceil(refresh_ms)))
    return round(refresh_ms / 2, 2)


def rows_from(report: dict) -> list[dict]:
    """perf-cron rows from pane-perf-terminal.py's report.json `summary` (pure)."""
    rows = []
    mode = report.get("in_tree")  # the page mode the bench's app reported (None: a bench before the field)
    for r in report.get("summary") if isinstance(report.get("summary"), list) else []:
        if not isinstance(r, dict):
            continue
        layout, action = r.get("layout"), r.get("action")
        if not isinstance(layout, str) or not isinstance(action, str) or not layout or not action:
            continue
        inactive = layout.endswith(INACTIVE)
        layout = layout[:-len(INACTIVE)] if inactive else layout  # the row keeps its name; the flag says how it ran
        refresh = r.get("refresh_ms") if isinstance(r.get("refresh_ms"), (int, float)) and 2 <= r["refresh_ms"] <= 50 \
            else None
        prefix = f"cef_resize.{action}.{layout}"
        if isinstance(r.get("missed"), (int, float)):
            rows.append({"name": f"{prefix}.missed", "p50": r["missed"], "p95": r["missed"], "unit": "frames",
                         "budget": 0, "floor": MISSED_FLOOR, "refresh_ms": refresh,
                         "window_inactive": inactive, "in_tree": mode})
        if isinstance(r.get("commit_p95_ms"), (int, float)):
            budget = commit_budget(action, refresh or DEFAULT_REFRESH_MS, mode)
            rows.append({"name": f"{prefix}.commit_p95_ms", "p50": r["commit_p95_ms"], "p95": r["commit_p95_ms"],
                         "unit": "ms", "budget": budget, "floor": COMMIT_FLOOR_MS, "refresh_ms": refresh,
                         "commit_max_ms": r.get("commit_max_ms"), "window_inactive": inactive, "in_tree": mode})
    return rows


def missing_from(rows: list[dict]) -> list[str]:
    """Why the report is incomplete (pure): a layout and action the bench gives with no rows."""
    have = {r["name"].rsplit(".", 1)[0] for r in rows if r["name"].endswith(".missed")}
    return [f"{a} {lay}: no rows" for a, lay in EXPECTED if f"cef_resize.{a}.{lay}" not in have]


def bench_cmd(args: argparse.Namespace, out: str) -> list[str]:
    """cef-resize-sync-bench.py's `light` command (pure)."""
    return [sys.executable, os.path.join(HERE, "pane-perf-terminal.py"), "--app", args.app, "--tag", args.tag,
            "--out", out, "--actions", ACTIONS, "--rounds", str(args.rounds), "--json", os.path.join(out, "report.json"),
            "--browser", "--layouts", LAYOUTS]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--json", required=True, help="the part's report.json")
    parser.add_argument("--out", default=None, help="split-spring's artifact folder (the bench's own output goes there)")
    parser.add_argument("--rounds", type=int, default=3)
    in_tree_mode.add_arguments(parser)
    # On unless asked otherwise: the cron's controller runs the part from its own list of args (cmuxterm-hq
    # build-fleet/cmd/controller/perf_cron.go perfCronParts), which need not carry PARTS' `--in-tree=on`.
    parser.set_defaults(in_tree="on")
    args, _rest = parser.parse_known_args(argv)  # split-spring's own args are not this suite's
    in_tree_mode.apply(args.in_tree)  # pane-perf-terminal.py's launch (bench_launch.BenchApp) passes it to the app
    out = os.path.join(args.out or os.path.dirname(os.path.abspath(args.json)), "cef-resize")
    os.makedirs(out, exist_ok=True)
    status = subprocess.run(bench_cmd(args, out), cwd=ROOT).returncode
    try:
        with open(os.path.join(out, "report.json")) as f:
            bench = json.load(f)
    except (OSError, ValueError):
        bench = {}
    # Rows of another page mode than the part asked for are not this series' rows, nor rows whose bench read no mode.
    # A bench whose page never ran read no mode and has no rows; missing_from names that.
    problem = in_tree_mode.mismatch(args.in_tree, bench.get("in_tree")) \
        if "in_tree" in bench or bench.get("summary") else None
    rows = [] if problem else rows_from(bench)
    report = {"rows": rows, "bench_status": status, "layouts": LAYOUTS, "actions": ACTIONS,
              **in_tree_mode.record(args.in_tree, bench.get("in_tree")), "summary": bench.get("summary"),
              "macos": bench.get("macos"), "host": bench.get("host")}
    missing = ([problem] if problem else []) + missing_from(rows)
    if missing:
        report["incomplete"] = missing
        if problem:
            print(f"cef-resize: {problem}", file=sys.stderr)
    with open(args.json, "w") as f:
        json.dump(report, f, indent=1)
    for r in rows:
        print(f"cef-resize: {r['name']} = {r['p95']} {r['unit']} (budget {r['budget']})")
    # pane-perf-terminal.py exits 1 when any round missed a frame; the rows carry that judgment, and the cron fetches
    # report.json only from a step that exits 0. A part with rows missing fails.
    return 1 if missing else 0


if __name__ == "__main__":
    raise SystemExit(main())
