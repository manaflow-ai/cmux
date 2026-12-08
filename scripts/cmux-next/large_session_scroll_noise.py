#!/usr/bin/env python3
"""The scroll gate's thresholds, from control runs: one build measured three or more times on one host.

  large_session_scroll_noise.py --out large_session_scroll_noise.json RUN[:SIDE] [RUN[:SIDE] ...]

RUN is a folder of large-session-run-here.sh (`<side>-<n>/report.json`); SIDE is `base` or `head` (both when left
out). Each side of each run is one control: the same app, the same host, run after run. `RUN:SIDE+RUN:SIDE` joins
the reports of one build measured over several runs into one control (refused when the commits differ). For every scroll-frames metric
the threshold is 1.5 times the widest range any control showed (large_session_summary.scroll_noise), so the file says
how far a metric moves with no change at all, and the gate asks for more than that. Run it again when the lane, the
host or the gestures change; commit the file it writes.

The file says which path its controls' scroll took into the app (`path`: the lane's `input.path`, "app" or "short").
One file is one path: controls on different paths, or one whose runs differ or could not prove theirs, are refused,
and the gate judges with these thresholds only a run on the same path (large_session_summary.scroll_gate). Controls
from a lane that did not read its path leave `path` null: such thresholds judge only a run that read none either.
"""

from __future__ import annotations

import argparse, glob, json, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import large_session_summary as summary  # noqa: E402


def controls(specs: list) -> tuple[list, list]:
    sides, sources = [], []
    for spec in specs:
        if "+" in spec:  # one build measured over several runs: their reports are one control
            groups = [[tuple(part.partition(":")[::2]) for part in spec.split("+")]]
        else:
            run, _, only = spec.partition(":")
            groups = [[(run, side)] for side in ((only,) if only else ("base", "head"))]
        for group in groups:
            values: dict = {}
            paths = [path for run, side in group for path in sorted(glob.glob(os.path.join(run, f"{side or 'head'}-*", "report.json")))]
            commits, took = set(), set()
            for path in paths:
                with open(path) as handle:
                    report = json.load(handle)
                commits.add(str((report.get("run_here") or {}).get("commit") or "")[:12])
                took.update(str(told.get("path")) for told in summary.scroll_input(report).values())
                for metric, value in summary.flatten(report).items():
                    if ".scroll_frames." in metric:
                        values.setdefault(metric, []).append(value)
            if len(commits) > 1:
                raise SystemExit(f"large-session-scroll-noise: {spec} mixes builds ({sorted(commits)}): a control is one build")
            if values and took - {"app", "short"} or len(took) > 1:
                raise SystemExit(f"large-session-scroll-noise: {spec}: its runs' scroll took {sorted(took)} into the app: a control is one proved path")
            if values:
                sides.append(values)
                sources.append({"runs_from": [f"{os.path.basename(os.path.normpath(run))}:{side or 'head'}" for run, side in group],
                                "runs": len(paths), "commit": next(iter(commits), ""), "path": next(iter(took), None)})
    took = {source["path"] for source in sources}
    if len(took) > 1:
        raise SystemExit(f"large-session-scroll-noise: the controls' scroll took different paths into the app ({sorted(map(str, took))}): "
                         "one file of thresholds is one path")
    return sides, sources


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("runs", nargs="+")
    ap.add_argument("--out", required=True)
    ap.add_argument("--factor", type=float, default=1.5)
    ap.add_argument("--host", default="")
    opts = ap.parse_args(argv)
    sides, sources = controls(opts.runs)
    rules = summary.scroll_noise(sides, opts.factor)
    with open(opts.out, "w") as handle:
        json.dump({"rule": f"worse = head's median over base's by more than max(pct% of base, abs), head's range past base's; "
                           f"pct and abs are {opts.factor:g} times the widest range one build showed over its own runs "
                           f"(at least {summary.STABLE_PCT:g}% and {summary.STABLE_ABS:g})",
                   "host": opts.host, "path": next((source["path"] for source in sources), None), "controls": sources, "thresholds": rules},
                  handle, indent=1, sort_keys=True)
        handle.write("\n")
    print(f"large-session-scroll-noise: {len(rules)} thresholds from {len(sides)} controls -> {opts.out}")
    return 0 if rules else 1


if __name__ == "__main__":
    sys.exit(main())
