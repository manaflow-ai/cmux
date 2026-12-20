#!/usr/bin/env python3
"""Fold metal-baseline-ios.sh's runs into one object per fixture and phase (the old-vs-Metal transcript baseline).

    python3 -I metal_baseline_ios_report.py --device "iPhone 17 Pro simulator" --os "iOS 27.2" RUN.json... > baseline-ios.json

Each RUN.json is a scroll bench report (`Documents/chat-bench.json`) named `<fixture>-<appearance>.json`. Phases:
`open` (the start line: the chat's rows standing after its transcript appeared, `openRowsMs`), `fling` (the
`flingUpToTop` and `flingDownToBottom` steps' frames together), `stream-30cps` and `stream-firehose` (the reader at
the newest row), `stream-reading` (the reader two screens up, one object per rate).

Frame numbers are display-link intervals (`p50`... `hitchRatioMsPerS`: ms a second frames came late by) and, under
`mainCpu`, the main thread's own CPU time in each frame (what a loaded host or a 60 Hz display cannot hide).
`memMB` is the app's phys_footprint, the in-process stress Mac and its records included (no reliable split).
A run's `<fixture>-<appearance>.host.json` (metal-baseline-ios.sh) adds `hostLoad`, the host's load before and after.
"""

from __future__ import annotations

import argparse
import json
import os
import sys


def stats(values: list[float], refresh: float) -> dict:
    if not values:
        return {"frames": 0}
    ordered = sorted(values)

    def pct(p: float) -> float:
        return round(ordered[min(len(ordered) - 1, round(p * (len(ordered) - 1)))], 2)

    out = {"frames": len(values), "p50": pct(0.5), "p95": pct(0.95), "p99": pct(0.99), "max": round(ordered[-1], 2),
           "over8ms": sum(v > 8.34 for v in values), "over16ms": sum(v > 16.7 for v in values)}
    if refresh > 0:
        seconds = sum(values) / 1000
        late = sum(v - refresh for v in values if v > refresh * 1.5)
        out["hitchRatioMsPerS"] = round(late / seconds, 2) if seconds else 0
    return out


def phase(fixture, name, steps, start, device, os_name, notes, appearance):
    frames = [float(v) for s in steps for v in s.get("frameMsRaw", [])]
    cpu = [float(v) for s in steps for v in s.get("cpuMsRaw", [])]
    refresh = min((float(s.get("refreshMs", 0)) for s in steps if float(s.get("refreshMs", 0)) > 0), default=0)
    f = stats(frames, refresh)
    blank = sum(s.get("blank", {}).get("frames", 0) for s in steps)
    shift = max((s.get("shift", {}).get("worstPt", 0) for s in steps), default=0)
    shift_frames = sum(s.get("shift", {}).get("frames", 0) for s in steps)
    mem = max((s.get("memMB", 0) for s in steps), default=start.get("memMB"))
    obj = {
        "fixture": fixture, "phase": name, "appearance": appearance,
        "frames": f.get("frames", 0), "p50": f.get("p50"), "p95": f.get("p95"), "p99": f.get("p99"), "max": f.get("max"),
        "over8ms": f.get("over8ms"), "over16ms": f.get("over16ms"), "hitchRatioMsPerS": f.get("hitchRatioMsPerS"),
        "blankFrames": blank, "ttffMs": None, "memMB": mem, "device": device, "os": os_name,
        "mainCpu": stats(cpu, 0), "refreshMs": refresh,
        "readShiftWorstPt": shift, "readShiftFrames": shift_frames,
        "traveledPt": sum(s.get("traveledPt", 0) for s in steps),
        "reachedEdge": [s.get("edge", {}).get("reached") for s in steps if "edge" in s],
        "notes": notes,
    }
    return obj


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--device", required=True)
    parser.add_argument("--os", required=True)
    parser.add_argument("runs", nargs="+")
    args = parser.parse_args()
    out = []
    for path in args.runs:
        name = os.path.basename(path).removesuffix(".json")
        fixture, _, appearance = name.rpartition("-")
        try:
            results = json.load(open(path))
        except (OSError, json.JSONDecodeError) as error:
            print(f"skip {path}: {error}", file=sys.stderr)
            continue
        start = next((r for r in results if r.get("start")), {})
        steps = {r.get("phase"): r for r in results if r.get("phase") and "frameMsRaw" in r}
        summary = next((r for r in results if r.get("summary")), {})
        ok = summary.get("ok", False)
        base = {"device": args.device, "os_name": args.os, "appearance": appearance}
        host_path = path.removesuffix(".json") + ".host.json"
        host = json.load(open(host_path)) if os.path.exists(host_path) else {}
        first = len(out)
        if start:
            out.append({
                "fixture": fixture, "phase": "open", "appearance": appearance, "frames": None, "p50": None, "p95": None,
                "p99": None, "max": start.get("openWorstFrameMs"), "over8ms": None, "over16ms": None, "hitchRatioMsPerS": None,
                "blankFrames": None, "ttffMs": start.get("openAskedToRowsMs") or None,
                "firstRowsMs": start.get("openAskedToFirstRowsMs") or None, "appearMs": start.get("openAskedToAppearMs"),
                "appearToRowsMs": start.get("openRowsMs"), "memMB": start.get("memMB"), "device": args.device,
                "os": args.os, "launchToRowsAppMs": start.get("launchToRowsAppMs"), "mockSetupMs": start.get("mockSetupMs"),
                "turnsInMemory": start.get("turns"), "rows": start.get("rows"), "contentHeightPt": start.get("contentHeight"),
                "notes": "ttffMs: the chat's open asked (a tap's place, after the stress Mac wrote the journal) to its newest rows "
                         "standing (loaded, positioned, the push landed); firstRowsMs: to the first frame the bench saw with a row "
                         "drawn (the bench watches from the push's end, appearMs); "
                         "launchToRowsAppMs: process start to the same, less the stress Mac writing the fixture's journal; "
                         "max: the longest frame until then",
            })
        if "flingUpToTop" in steps or "flingDownToBottom" in steps:
            out.append(phase(fixture, "fling", [steps[k] for k in ("flingUpToTop", "flingDownToBottom") if k in steps], start,
                             notes="constant 8000 pt/s up from the newest row for at most 45 s (or to the first turn), "
                                   "then down for at most 45 s" + ("" if ok else "; the run ended with an error"), **base))
        for label, rate in (("stream30", "stream-30cps"), ("firehose", "stream-firehose")):
            if f"{label}Follow" in steps:
                out.append(phase(fixture, rate, [steps[f"{label}Follow"]], start,
                                 notes=f"{rate}: the stream fixture appended to a new answer, ~40-byte pieces, reader at the "
                                       "newest row (following), 12 s", **base))
            if f"{label}Reading" in steps:
                out.append(phase(fixture, "stream-reading", [steps[f"{label}Reading"]], start,
                                 notes=f"{rate}, reader two screens up, 12 s: readShiftWorstPt is how far a row on screen moved "
                                       "without the reader scrolling", **base))
        if not start:
            out.append({"fixture": fixture, "phase": "open", "appearance": appearance, "device": args.device, "os": args.os,
                        "notes": "no start line: " + str(summary.get("error", "the transcript never loaded"))})
        for obj in out[first:]:
            obj["hostLoad"] = {k: host[k] for k in ("host", "loadBefore", "loadAfter") if k in host} or None
    json.dump(out, sys.stdout, indent=1)
    print()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
