#!/usr/bin/env python3
"""Summarize Chief conversation bench runs (cmux-next-ios/verify/chief-bench.md).

    chief-bench.py [--check] [--sections] [--json OUT] [--markdown OUT] LABEL=PATH [LABEL=PATH ...]
    chief-bench.py --stacks FOLDER [--stacks-top N] [--stacks-phase NAME]

PATH is a file or a folder holding what `ChiefBenchUITests` left: a console log with
`CMUX_CHIEF_BENCH_JSON {...}` lines, or exported `chief-bench-<scenario>` attachments. Give the
same LABEL more than once (or a folder of several runs) to pool runs: timings are medians across
runs, shifts and counts the worst seen. With two labels the table shows both, first to second
(before, after). `--check` holds the last label to the targets below and exits 1 on a miss.
`--sections` prints where each phase's main-thread time went (the recorder's sections).
`--late` prints each late frame of the last label: when, how long, what the simulator's host did
to the app during it (how long its threads waited for a core, the share of its CPU time on
performance cores) and the call stacks the main thread was sampled in. `--check` prints them too
when a target is missed.
`--stacks FOLDER` reads the `chief-bench-stacks-<scenario>-<phase>` attachments (the main thread's
call stacks, sampled every 2 ms while it was busy) and prints, per phase, the functions most often
on the stack and the functions the samples ended in.
"""

from __future__ import annotations

import argparse
import collections
import json
import os
import statistics
import sys
from pathlib import Path

MARK = "CMUX_CHIEF_BENCH_JSON "

# Phases where nothing may move at all, and phases where a reader in history may not be moved.
STILL = {"open-cold", "open-again", "open-kept", "deep-rest", "after-rest"}
READER = {"burst-reading", "stream-reading", "stream-flinging"}
# Phases where a tap on the status bar scrolls to the top of what is loaded: nothing may move
# once the scroll is there, the page above landing included.
TOP = {"top-tap", "top-tap-again", "top-tap-waiting", "top-tap-waiting-again"}

# Phases that begin with one action that replaces what is on screen (the screen opens, the reader
# jumps to the newest message, the keyboard comes up). The main thread's one longest turn there
# is the answer to that action: a wait before anything moves, not a hitch in something moving. It
# is held to its own bar (an open by `openMs`, the others by RESPONSE_BAR_MS) and left out of the
# phase's lateness; every other frame of the phase counts as usual.
RESPONSE = {"open-cold", "open-again", "open-kept", "return-newest", "keyboard-open", "keyboard-close"}

# Targets. Shifts in points; times in ms; `late` in ms per second (Apple calls under 5 ms/s good).
SHIFT_BAR = 0.5
LATE_BAR = 5.0
OPEN_BAR_MS = 400.0
RESPONSE_BAR_MS = 100.0
# Frames whose main-thread time went past a 60 Hz frame's budget, outside a RESPONSE phase's
# response: none (Aziz, 2026-12-10: "0 hitches"). The lateness rate above stays as the measure
# of how much; this is whether.
LATE_FRAMES_BAR = 0
FRAME_MS = 1000.0 / 60

# Worst-of-runs metrics; the rest are medians.
WORST = {
    "stillShiftMax", "stillShiftSum", "stillShiftFrames", "rigidShiftMax", "rigidShiftFrames", "readerShiftMax",
    "readerShifts", "followJumps", "screenLandings", "followJumpMax", "flightJumpMax", "flightJumpFrames", "messagesMax", "rowsMax",
    "layoutsMax", "keptMax", "memoryPeakMB", "edgeFrames", "updateMaxMs", "cpuMaxMs", "maxMs",
    "behindAtEnd", "offscreenShiftMax", "scrollTailMax", "topRestShiftMax", "topRestLostFrames", "cpuLateFramesHeld", "cpuLeadMs",
    "otherPageBodies",
}


_MARK_BYTES = MARK.encode("ascii")
_SKIP_MEDIA_EXTS = frozenset({".png", ".jpg", ".mp4", ".mov", ".zip", ".xcresult"})


def _parse_manifest_names(manifests: list[Path]) -> dict[Path, str]:
    names: dict[Path, str] = {}
    for manifest in manifests:
        try:
            with open(manifest, "r", encoding="utf-8", errors="replace") as fh:
                tests = json.load(fh)
        except (OSError, json.JSONDecodeError):
            continue
        parent = manifest.parent
        for test in tests if isinstance(tests, list) else []:
            for attachment in test.get("attachments", []) if isinstance(test, dict) else []:
                file, name = attachment.get("exportedFileName"), attachment.get("suggestedHumanReadableName")
                if isinstance(file, str) and isinstance(name, str):
                    names[parent / file] = name
    return names


def _walk_files_and_manifests(folder: Path) -> tuple[list[tuple[Path, str, int]], list[Path]]:
    files: list[tuple[Path, str, int]] = []
    manifests: list[Path] = []
    stack = [str(folder)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.is_file(follow_symlinks=True):
                            name = entry.name
                            p = Path(entry.path)
                            if name == "manifest.json":
                                manifests.append(p)
                            _, ext = os.path.splitext(name)
                            if ext not in _SKIP_MEDIA_EXTS:
                                size = entry.stat(follow_symlinks=True).st_size
                                if size <= 200_000_000:
                                    files.append((p, name, size))
                    except OSError:
                        continue
        except OSError:
            continue
    files.sort(key=lambda item: item[0])
    manifests.sort()
    return files, manifests


def exported_names(folder: Path) -> dict[Path, str]:
    """The attachment each exported file is, where the export names files by id.

    `xcresulttool export attachments` writes `<id>.<ext>` files and a `manifest.json` that gives
    each one's name (`chief-bench-history_0_<id>.json`); older exports named the files themselves.
    """
    manifests: list[Path] = []
    stack = [str(folder)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name == "manifest.json" and entry.is_file(follow_symlinks=True):
                            manifests.append(Path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    manifests.sort()
    return _parse_manifest_names(manifests)


def results_in(path: Path) -> list[dict]:
    """Every scenario result under `path`."""
    found: list[dict] = []
    if path.is_file():
        _, ext = os.path.splitext(path.name)
        try:
            size = path.stat().st_size
        except OSError:
            return []
        entries = [] if (ext in _SKIP_MEDIA_EXTS or size > 200_000_000) else [(path, path.name, size)]
        names: dict[Path, str] = {}
    else:
        entries, manifests = _walk_files_and_manifests(path)
        names = _parse_manifest_names(manifests)
    mark_len = len(MARK)
    for file, fname, _ in entries:
        name = names.get(file, fname)
        try:
            with open(file, "rb") as fh:
                raw = fh.read()
        except OSError:
            continue
        if _MARK_BYTES in raw:
            for raw_line in raw.splitlines():
                if _MARK_BYTES not in raw_line:
                    continue
                line = raw_line.decode("utf-8", errors="replace")
                at = line.find(MARK)
                if at < 0:
                    continue
                try:
                    found.append(json.loads(line[at + mark_len:]))
                except json.JSONDecodeError:
                    continue
        elif "chief-bench-" in name and "trace" not in name and "stacks" not in name:
            try:
                value = json.loads(raw.decode("utf-8", errors="replace"))
            except json.JSONDecodeError:
                continue
            if isinstance(value, dict) and "phases" in value:
                found.append(value)
    # A log and its exported attachment carry the same run: keep one of each.
    unique: dict[str, dict] = {}
    for result in found:
        unique.setdefault(json.dumps(result, sort_keys=True), result)
    return list(unique.values())


def pool(results: list[dict]) -> dict:
    """{(scenario, phase): {metric: value}} and the runs behind each."""
    samples: dict[tuple[str, str], dict[str, list[float]]] = {}
    limits: dict[str, int] = {}
    order: list[tuple[str, str]] = []
    for result in results:
        limits.update(result.get("limits", {}))
        for phase in result.get("phases", []):
            key = (result.get("scenario", "?"), phase["name"])
            if key not in samples:
                samples[key] = {}
                order.append(key)
            for name, value in phase.items():
                if isinstance(value, bool) or name in {"name"}:
                    continue
                # Only a phase that opens the conversation has an open time (results before
                # schema 2 carried the last open's into every later phase).
                if name == "openMs" and not phase["name"].startswith("open"):
                    continue
                if name == "sectionsMs" and isinstance(value, dict):
                    for section, ms in value.items():
                        samples[key].setdefault("section:" + section, []).append(float(ms))
                    continue
                if name == "pageLandMs":
                    if value:
                        samples[key].setdefault("pageLandP50Ms", []).append(statistics.median(value))
                        samples[key].setdefault("pageLandMaxMs", []).append(max(value))
                        samples[key].setdefault("pages", []).append(len(value))
                elif isinstance(value, (int, float)):
                    samples[key].setdefault(name, []).append(float(value))
            # Per run, before pooling: the worst turn of one run is not taken from another's sum.
            samples[key].setdefault("cpuLateHeld", []).append(late(phase["name"], phase))
            frames = late_frames(phase["name"], phase)
            if frames is not None:
                samples[key].setdefault("cpuLateFramesHeld", []).append(frames)
    pooled: dict[tuple[str, str], dict[str, float]] = {}
    for key in order:
        pooled[key] = {"runs": float(max(len(v) for v in samples[key].values()))}
        for name, values in samples[key].items():
            worst = name in WORST or name == "pageLandMaxMs"
            pooled[key][name] = max(values) if worst else statistics.median(values)
    return {"phases": pooled, "limits": limits, "order": order}


def late(phase: str, m: dict) -> float:
    """A phase's main-thread lateness at 60 Hz (ms/s), without the response turn of a RESPONSE phase."""
    value = m.get("cpuLate60MsPerSecond", 0)
    if phase not in RESPONSE:
        return value
    # The response as the recorder marks it (2026-12-10): the phase's frames up to the first
    # one that shows something moved. It can be more than one turn (the keyboard's: the turn
    # that takes focus, then the system's that builds the keyboard), and it is the phase's
    # start, not its worst frame wherever that fell.
    if "cpuLeadLate60Ms" in m and m.get("cpuSeconds", 0) > 0:
        return max(0.0, m.get("cpuLate60Ms", 0) - m["cpuLeadLate60Ms"]) / m["cpuSeconds"]
    turn = max(0.0, m.get("cpuMaxMs", 0) - FRAME_MS)
    # The rate is over the frames' own span (`cpuSeconds`), not the phase's wall time (`seconds`,
    # which also holds the commands that begin and end the phase: 5.0 s against 3.7 s in an
    # open). Taking the turn out of `value * seconds` left time that was never late: an open
    # whose one late frame was its response turn read 27.5 ms/s "after its response turn".
    if m.get("cpuSeconds", 0) > 0 and "cpuLate60Ms" in m:
        return max(0.0, m["cpuLate60Ms"] - turn) / m["cpuSeconds"]
    # Results from before both were written: one late frame is the response turn itself.
    # With more, the wall time gives an upper bound.
    if "cpuOver60Frames" in m and m["cpuOver60Frames"] <= 1:
        return 0.0
    seconds = m.get("seconds", 0)
    if seconds <= 0:
        return value
    return max(0.0, value * seconds - turn) / seconds


def late_frames(phase: str, m: dict) -> float | None:
    """Frames past a 60 Hz frame's budget, without those of a RESPONSE phase's response; None when unknown."""
    if "cpuOver60Frames" not in m:
        return None
    frames = m["cpuOver60Frames"]
    if phase not in RESPONSE:
        return frames
    if "cpuLeadOver60Frames" in m:
        return max(0.0, frames - m["cpuLeadOver60Frames"])
    # Results from before the recorder marked the response: its one turn.
    return max(0.0, frames - 1)


def check(pooled: dict) -> list[str]:
    """What misses its target."""
    misses: list[str] = []
    limits = pooled["limits"]
    cap = limits.get("windowCap", limits.get("windowTrimThreshold", 1500)) + limits.get("windowSlack", 200)
    for (scenario, phase), m in pooled["phases"].items():
        where = f"{scenario}/{phase}"
        if phase in STILL or phase in READER:
            for metric in ("stillShiftMax", "readerShiftMax", "rigidShiftMax"):
                if m.get(metric, 0) > SHIFT_BAR:
                    misses.append(f"{where}: {metric} {m[metric]:.2f} pt (target {SHIFT_BAR})")
        if phase in TOP and m.get("topRestShiftMax", 0) > SHIFT_BAR:
            misses.append(f"{where}: a row moved {m['topRestShiftMax']:.2f} pt after a scroll came to the top of what was loaded (target {SHIFT_BAR})")
        if phase in TOP and m.get("topRestLostFrames", 0) > 0:
            misses.append(f"{where}: the transcript jumped away from the top of what was loaded in {int(m['topRestLostFrames'])} frames after a scroll came there")
        if m.get("followJumps", 0) > 0:
            misses.append(f"{where}: {int(m['followJumps'])} updates moved a following reader without animation (worst {m.get('followJumpMax', 0):.1f} pt)")
        if m.get("messagesMax", 0) > cap:
            misses.append(f"{where}: window held {int(m['messagesMax'])} messages (cap {cap})")
        kept_cap = limits.get("keptCap", cap)
        if m.get("keptMax", 0) > kept_cap:
            misses.append(f"{where}: kept-history cache held {int(m['keptMax'])} messages in memory (cap {kept_cap})")
        if m.get("cpuLateHeld", 0) > LATE_BAR:
            apart = " after its response turn" if phase in RESPONSE else ""
            misses.append(f"{where}: main thread late {m['cpuLateHeld']:.1f} ms/s at 60 Hz{apart} (target {LATE_BAR})")
        if m.get("cpuLateFramesHeld", 0) > LATE_FRAMES_BAR:
            apart = " after its response" if phase in RESPONSE else ""
            misses.append(f"{where}: {int(m['cpuLateFramesHeld'])} frames took more main-thread time than a 60 Hz frame has{apart} (target {LATE_FRAMES_BAR})")
        if phase in RESPONSE and "openMs" not in m:
            if "cpuLeadMs" in m:
                if m["cpuLeadMs"] > RESPONSE_BAR_MS:
                    misses.append(f"{where}: the response took {m['cpuLeadMs']:.0f} ms of main thread before anything moved (target {RESPONSE_BAR_MS:.0f})")
            elif m.get("cpuMaxMs", 0) > RESPONSE_BAR_MS:
                misses.append(f"{where}: the response turn took {m['cpuMaxMs']:.0f} ms of main thread (target {RESPONSE_BAR_MS:.0f})")
        if m.get("behindAtEnd", 0) > 0 and phase in STILL:
            misses.append(f"{where}: the transcript was {int(m['behindAtEnd'])} messages behind at rest")
        if "openMs" in m and m["openMs"] > OPEN_BAR_MS:
            misses.append(f"{where}: open took {m['openMs']:.0f} ms (target {OPEN_BAR_MS:.0f})")
    return misses


COLUMNS = [
    ("openMs", "open ms", 0),
    ("hitchMsPerSecond", "hitch ms/s", 1),
    ("cpuLate60MsPerSecond", "main late ms/s @60", 1),
    ("cpuLateHeld", "held to 5", 1),
    ("cpuLateFramesHeld", "late frames", 0),
    ("cpuLeadMs", "response ms", 0),
    ("cpuHarnessMs", "harness ms", 0),
    ("otherPageBodies", "other pages' bodies", 0),
    ("hostWaitMsPerSecond", "host wait ms/s", 1),
    ("hostPerformanceShare", "on P cores", 2),
    ("cpuLate120MsPerSecond", "@120", 1),
    ("softwareDrawMsPerSecond", "sw draw ms/s", 1),
    ("cpuP95Ms", "main p95 ms", 1),
    ("cpuMaxMs", "main max ms", 1),
    ("updateMaxMs", "update max ms", 1),
    ("stillShiftMax", "still shift pt", 2),
    ("offscreenShiftMax", "before on screen pt", 2),
    ("scrollTailMax", "fling tail pt", 2),
    ("readerShiftMax", "reader shift pt", 2),
    ("rigidShiftMax", "rigid pt", 2),
    ("flightJumpMax", "flight jump pt", 2),
    ("topRestShiftMax", "after top pt", 2),
    ("topRestLostFrames", "after top lost frames", 0),
    ("followJumps", "follow jumps", 0),
    ("screenLandings", "screen landings", 0),
    ("behindAtEnd", "behind at end", 0),
    ("edgeFrames", "edge frames", 0),
    ("messagesMax", "window max", 0),
    ("keptMax", "kept max", 0),
    ("memoryPeakMB", "peak MB", 0),
    ("memoryEndMB", "end MB", 0),
]


def markdown(labels: list[str], pooled: dict[str, dict]) -> str:
    lines = []
    head = ["scenario / phase", "runs"] + [title for _, title, _ in COLUMNS]
    lines.append("| " + " | ".join(head) + " |")
    lines.append("|" + "---|" * len(head))
    order: list[tuple[str, str]] = []
    for label in labels:
        for key in pooled[label]["order"]:
            if key not in order:
                order.append(key)
    for key in order:
        cells = [f"{key[0]} / {key[1]}"]
        cells.append(" → ".join(str(int(pooled[label]["phases"].get(key, {}).get("runs", 0))) for label in labels))
        for metric, _, places in COLUMNS:
            parts = []
            for label in labels:
                value = pooled[label]["phases"].get(key, {}).get(metric)
                parts.append("–" if value is None else f"{value:.{places}f}")
            cells.append(" → ".join(parts) if len(set(parts)) > 1 or len(parts) == 1 else parts[0])
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines) + "\n"


def late_frames_detail(results: list[dict], stack_frames: int = 6) -> str:
    """Each late frame of each run: when, how long, what the host did during it, where it was.

    A frame that waited for a core, or ran on efficiency cores, is long for no work of the
    app's: a shared simulator host that compiles beside the bench does both. The figures are
    printed, not judged: a late frame stays a miss, and the reader sees which to run again.
    """
    lines: list[str] = []
    for run, result in enumerate(results, 1):
        for phase in result.get("phases", []):
            frames = phase.get("lateFrames") or []
            if not frames:
                continue
            host = ""
            if phase.get("hostWaitMsPerSecond") is not None:
                share = phase.get("hostPerformanceShare")
                host = f"; host: threads waited {phase['hostWaitMsPerSecond']:.1f} ms/s for a core" + (
                    "" if share is None else f", {100 * share:.0f}% of CPU time on performance cores")
            lines.append(f"{result.get('scenario', '?')}/{phase.get('name', '?')} (run {run}): {len(frames)} late frame(s){host}")
            for frame in frames:
                wait, share = frame.get("hostWaitMs"), frame.get("hostPerformanceShare")
                what = "response" if frame.get("response") else "after the response" if phase.get("name") in RESPONSE else "frame"
                lines.append(
                    f"  t={frame.get('t', 0):.3f} s  {frame.get('ms', 0):.1f} ms of main thread in a {frame.get('intervalMs', 0):.1f} ms interval ({what})"
                    + ("" if wait is None else f"; waited {wait:.1f} ms for a core")
                    + ("" if share is None else f"; {100 * share:.0f}% on performance cores"))
                on = frame.get("on") or []
                if on:
                    lines.append("      on the stack (ms): " + "; ".join(
                        f"{ms} {name}" for name, _, ms in (entry.rpartition(" ") for entry in on)))
                for stack in frame.get("stacks") or []:
                    names, _, count = stack.rpartition(" ")
                    inner = names.split(";")[-stack_frames:]
                    ms = int(count) * SAMPLE_MS if count.isdigit() else 0
                    lines.append(f"      {ms:4.0f} ms  " + " > ".join(inner))
    return "\n".join(lines)


def sections(labels: list[str], pooled: dict[str, dict], top: int = 8) -> str:
    """Per phase, the sections that took the most main-thread time (ms over the phase)."""
    lines = []
    for label in labels:
        lines.append(f"## {label}: main-thread time by section (ms in the phase; sections nest)")
        for key in pooled[label]["order"]:
            m = pooled[label]["phases"][key]
            found = sorted(((v, k[len("section:"):]) for k, v in m.items() if k.startswith("section:")), reverse=True)
            if not found:
                continue
            seconds = m.get("seconds", 0)
            lines.append(f"- {key[0]} / {key[1]} ({seconds:.1f} s, {int(m.get('updates', 0))} updates): "
                         + "; ".join(f"{name} {ms:.0f}" for ms, name in found[:top]))
    return "\n".join(lines) + "\n"


SAMPLE_MS = 2.0


def stacks(folder: Path, top: int = 25, only: str | None = None) -> str:
    """Per phase, where the main thread's busy samples were (folded stacks: `a;b;c count`)."""
    lines: list[str] = []
    named = {file: name for file, name in exported_names(folder).items() if name.startswith("chief-bench-stacks-")}
    try:
        with os.scandir(folder) as it:
            for entry in it:
                if entry.name.startswith("chief-bench-stacks-") and entry.name.endswith(".txt"):
                    named[Path(entry.path)] = entry.name
    except OSError:
        pass
    for file, name in sorted(named.items(), key=lambda item: item[1]):
        # `chief-bench-stacks-<scenario>-<phase>`, then the export's `_0_<id>` and the extension.
        phase = Path(name).stem[len("chief-bench-stacks-"):].split("_0_")[0]
        if only and only not in phase:
            continue
        total = 0
        on_stack: collections.Counter[str] = collections.Counter()
        ended: collections.Counter[str] = collections.Counter()
        for line in file.read_text(errors="replace").splitlines():
            stack, _, count = line.rpartition(" ")
            if not stack or not count.isdigit():
                continue
            frames = stack.split(";")
            total += int(count)
            ended[frames[-1]] += int(count)
            for name in set(frames):
                on_stack[name] += int(count)
        if not total:
            continue
        lines.append(f"## {phase}: {total} busy samples, about {total * SAMPLE_MS:.0f} ms of main thread")
        lines.append("on the stack (ms, share):")
        shown = 0
        for name, count in on_stack.most_common():
            # The run loop and the app's entry are under every sample: they say nothing.
            if count >= total * 0.97:
                continue
            lines.append(f"  {count * SAMPLE_MS:7.0f}  {100 * count / total:4.0f}%  {name}")
            shown += 1
            if shown == top:
                break
        lines.append("ended in (ms, share):")
        for name, count in ended.most_common(max(5, top // 2)):
            lines.append(f"  {count * SAMPLE_MS:7.0f}  {100 * count / total:4.0f}%  {name}")
        lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("inputs", nargs="*", metavar="LABEL=PATH")
    parser.add_argument("--stacks", metavar="FOLDER", help="print where each phase's main-thread samples were")
    parser.add_argument("--stacks-top", type=int, default=25, help="functions listed per phase (default 25)")
    parser.add_argument("--stacks-phase", help="only phases whose name contains this")
    parser.add_argument("--check", action="store_true", help="hold the last label to the targets")
    parser.add_argument("--sections", action="store_true", help="print where each phase's main-thread time went")
    parser.add_argument("--late", action="store_true", help="print each late frame of the last label, with the host's figures and its stacks")
    parser.add_argument("--json", help="write the pooled numbers here")
    parser.add_argument("--markdown", help="write the table here")
    args = parser.parse_args()
    if args.stacks:
        print(stacks(Path(args.stacks), args.stacks_top, args.stacks_phase))
        if not args.inputs:
            return 0
    elif not args.inputs:
        parser.error("give LABEL=PATH, or --stacks FOLDER")

    labels: list[str] = []
    runs: dict[str, list[dict]] = {}
    for item in args.inputs:
        label, _, path = item.partition("=")
        if not path:
            parser.error(f"{item}: expected LABEL=PATH")
        if label not in runs:
            labels.append(label)
            runs[label] = []
        runs[label].extend(results_in(Path(path)))
    pooled = {label: pool(runs[label]) for label in labels}
    for label in labels:
        if not pooled[label]["phases"]:
            print(f"chief-bench: no results under label {label}", file=sys.stderr)
            return 2
    table = markdown(labels, pooled)
    print(" → ".join(labels))
    print(table)
    if args.sections:
        print(sections(labels, pooled))
    if args.markdown:
        Path(args.markdown).write_text(table)
    if args.json:
        out = {
            label: {
                "limits": pooled[label]["limits"],
                "phases": [{"scenario": s, "phase": p, **pooled[label]["phases"][(s, p)]} for s, p in pooled[label]["order"]],
                "misses": check(pooled[label]),
            }
            for label in labels
        }
        Path(args.json).write_text(json.dumps(out, indent=1, sort_keys=True) + "\n")
    status = 0
    for label in labels:
        misses = check(pooled[label])
        print(f"{label}: {len(misses)} target(s) missed")
        for miss in misses:
            print(f"  {miss}")
        if args.check and label == labels[-1] and misses:
            status = 1
        if label == labels[-1] and (args.late or (args.check and misses)):
            detail = late_frames_detail(runs[label])
            if detail:
                print("late frames:")
                print(detail)
    return status


if __name__ == "__main__":
    sys.exit(main())
