#!/usr/bin/env python3
"""The tab transitions bench's report (tab-zoom-stress.sh): reads the `TABZOOM_BENCH` lines that
TabZoomStressUITests printed (an evidence.zip, or a folder holding its console logs), prints the
lines, a summary table per fixture, shape and transition, and the verdict on bars 1 and 2.

Exit 0: every transition of the matrix ran its repetitions and every repetition passed both bars.
1: a repetition missed a frame or started late, or the bench could not drive one (a
`TABZOOM_BENCH_UNDRIVEN` line: no card to tap, a second tap that did not turn the zoom), the app
quit mid-bench (a `TABZOOM_BENCH_CRASHED` line), or a transition has fewer than its repetitions: a transition the bench cannot drive fails the run, it
is not skipped. 2: no measurement found.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import zipfile
from collections import Counter, OrderedDict
from pathlib import Path

LINE = re.compile(r"TABZOOM_BENCH (\{.*\})\s*$")
UNDRIVEN = re.compile(r"TABZOOM_BENCH_UNDRIVEN (\{.*\})\s*$")
CONFIG = re.compile(r"TABZOOM_BENCH_CONFIG (\{.*\})\s*$")
CRASHED = re.compile(r"TABZOOM_BENCH_CRASHED (\{.*\})\s*$")
REPS = 10
# Every transition of the matrix, per fixture and shape (TabZoomStressUITests.bench): S adds a card deep in the grid.
MATRIX = [("T1", "tabs"), ("T2", "done"), ("T4", "pinch-to-grid"), ("T2", "done-after-pinch"), ("T4", "pinch-back"),
          ("T5", "reverse-to-page"), ("T5", "reverse-to-grid"), ("T5", "card-while-arriving"),
          ("T3", "terminal"), ("T3", "chat"), ("T3", "web"), ("T7", "new-terminal"), ("T6", "x"), ("T6", "swipe"),
          ("T8", "cold-grid")]
MATRIX_S = [("T3", "deep")]
LIMITS = {"T1": 34.0, "T2": 34.0, "T4": 34.0, "T5": 34.0, "T3": 67.0, "T6": 67.0, "T7": 67.0, "T8": 67.0}


_TEXT_EXTS = frozenset({".log", ".txt", ".md", ".jsonl", ""})
_PATTERN_NEEDLES = {
    LINE: "TABZOOM_BENCH ",
    UNDRIVEN: "TABZOOM_BENCH_UNDRIVEN ",
    CONFIG: "TABZOOM_BENCH_CONFIG ",
    CRASHED: "TABZOOM_BENCH_CRASHED ",
}


def _iter_text_paths(root: Path) -> list[str]:
    found: list[str] = []
    stack = [str(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.is_file(follow_symlinks=True):
                            _, ext = os.path.splitext(entry.name)
                            if ext in _TEXT_EXTS:
                                found.append(entry.path)
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort()
    return found


def texts(source: Path):
    """Every text file in the evidence (zip members, files under a folder, or one log), as (name, text)."""
    if source.is_file() and not zipfile.is_zipfile(source):
        yield str(source), source.read_text(errors="replace")
        return
    if source.is_dir():
        for path in _iter_text_paths(source):
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    yield path, fh.read()
            except OSError:
                continue
        return
    with zipfile.ZipFile(source) as z:
        for name in sorted(z.namelist()):
            if name.endswith((".log", ".txt", ".md", ".jsonl")) or "console" in name or "stdout" in name:
                yield name, z.read(name).decode("utf-8", errors="replace")


def collect(source: Path) -> tuple[list[dict], list[dict], list[dict], list[dict]]:
    """Extract rows, undriven, configs, and crashed lines in a single evidence pass."""
    seen_rows: OrderedDict[tuple, dict] = OrderedDict()
    seen_undriven: OrderedDict[str, dict] = OrderedDict()
    seen_configs: OrderedDict[str, dict] = OrderedDict()
    seen_crashed: OrderedDict[str, dict] = OrderedDict()
    for _, text in texts(source):
        if "TABZOOM_BENCH" not in text:
            continue
        for line in text.splitlines():
            if "TABZOOM_BENCH" not in line:
                continue
            if "TABZOOM_BENCH " in line:
                m = LINE.search(line)
                if m:
                    try:
                        row = json.loads(m.group(1))
                    except json.JSONDecodeError:
                        pass
                    else:
                        key = (row.get("fixture"), row.get("shape"), row.get("t"), row.get("variant"), row.get("rep"))
                        seen_rows[key] = row
            if "TABZOOM_BENCH_UNDRIVEN " in line:
                m = UNDRIVEN.search(line)
                if m:
                    try:
                        seen_undriven[m.group(1)] = json.loads(m.group(1))
                    except json.JSONDecodeError:
                        pass
            if "TABZOOM_BENCH_CONFIG " in line:
                m = CONFIG.search(line)
                if m:
                    try:
                        seen_configs[m.group(1)] = json.loads(m.group(1))
                    except json.JSONDecodeError:
                        pass
            if "TABZOOM_BENCH_CRASHED " in line:
                m = CRASHED.search(line)
                if m:
                    try:
                        seen_crashed[m.group(1)] = json.loads(m.group(1))
                    except json.JSONDecodeError:
                        pass
    return list(seen_rows.values()), list(seen_undriven.values()), list(seen_configs.values()), list(seen_crashed.values())


def rows(source: Path) -> list[dict]:
    """The repetitions, once each (a line can be in a log and in its console copy)."""
    seen: OrderedDict[tuple, dict] = OrderedDict()
    for _, text in texts(source):
        if "TABZOOM_BENCH " not in text:
            continue
        for line in text.splitlines():
            if "TABZOOM_BENCH " not in line:
                continue
            m = LINE.search(line)
            if not m:
                continue
            try:
                row = json.loads(m.group(1))
            except json.JSONDecodeError:
                continue
            key = (row.get("fixture"), row.get("shape"), row.get("t"), row.get("variant"), row.get("rep"))
            seen[key] = row
    return list(seen.values())


def matched(source: Path, pattern: re.Pattern) -> list[dict]:
    """The JSON of every line matching `pattern`, once each."""
    seen: OrderedDict[str, dict] = OrderedDict()
    needle = _PATTERN_NEEDLES.get(pattern)
    for _, text in texts(source):
        if needle is not None and needle not in text:
            continue
        for line in text.splitlines():
            if needle is not None and needle not in line:
                continue
            m = pattern.search(line)
            if not m:
                continue
            try:
                seen[m.group(1)] = json.loads(m.group(1))
            except json.JSONDecodeError:
                continue
    return list(seen.values())


def coverage(all_rows: list[dict], configs: list[dict], expected: list[tuple[str, str]] = ()) -> list[str]:
    """The transitions of the matrix with fewer than REPS measured repetitions, per fixture and shape run, and per
    fixture and shape `expected` (the tests the run asked for: one that crashed before it printed anything is short
    every transition, not left out)."""
    runs = OrderedDict(((f, s), None) for f, s in expected)
    runs.update(((c.get("fixture"), c.get("shape")), None) for c in configs)
    counts: Counter[tuple] = Counter()
    for r in all_rows:
        f, s = r.get("fixture"), r.get("shape")
        runs.setdefault((f, s), None)
        counts[(f, s, r.get("t"), r.get("variant"))] += 1
    short = []
    for fixture, shape in runs:
        for t, variant in MATRIX + (MATRIX_S if fixture == "S" else []):
            n = counts.get((fixture, shape, t, variant), 0)
            if n < REPS:
                short.append(f"{fixture} {shape} {t} {variant}: {n} of {REPS} repetitions")
    return short


def judge(row: dict) -> tuple[bool, bool]:
    """(bar 1 holds, bar 2 holds) for one repetition."""
    limit = LIMITS.get(row.get("t", ""), 67.0)
    start = float(row.get("benchStartMs", row.get("inputMs", 0)))
    return int(row.get("missed", 1)) == 0, start <= limit


def summary(all_rows: list[dict]) -> tuple[list[str], int, int]:
    groups: OrderedDict[tuple, list[dict]] = OrderedDict()
    for r in sorted(all_rows, key=lambda r: (r.get("fixture", ""), r.get("shape", ""), r.get("t", ""), r.get("variant", ""))):
        groups.setdefault((r.get("fixture"), r.get("shape"), r.get("t"), r.get("variant")), []).append(r)
    out = [
        "| fixture | shape | T | variant | reps | missed frames (reps) | start worst ms | start median ms | limit | over 8.3 ms | long turns (worst ms) | fps | host load (cores) | bar 1 | bar 2 |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    bar1_fail = bar2_fail = 0
    for (fixture, shape, t, variant), group in groups.items():
        starts = sorted(float(r.get("benchStartMs", 0)) for r in group)
        missed = sum(int(r.get("missed", 0)) for r in group)
        missed_reps = sum(1 for r in group if int(r.get("missed", 0)) > 0)
        judged = [judge(r) for r in group]
        g_b1_fail = sum(1 for ok1, _ in judged if not ok1)
        g_b2_fail = sum(1 for _, ok2 in judged if not ok2)
        b1 = g_b1_fail == 0
        b2 = g_b2_fail == 0
        bar1_fail += g_b1_fail
        bar2_fail += g_b2_fail
        turns = sum(int(r.get("longTurns", 0)) for r in group)
        worst_turn = max(float(r.get("longTurnWorstMs", 0)) for r in group)
        # The simulator's Mac's 1-minute load at each row's end (rows from before the app logged it say "?").
        loads = sorted(float(r["hostLoad"]) for r in group if "hostLoad" in r)
        cores = max((int(r.get("hostCores", 0)) for r in group), default=0)
        load = f"{loads[len(loads) // 2]:.0f} median, {loads[-1]:.0f} max ({cores})" if loads else "?"
        out.append(
            f"| {fixture} | {shape} | {t} | {variant} | {len(group)} | {missed} ({missed_reps}) | {starts[-1]:.1f} | "
            f"{starts[len(starts) // 2]:.1f} | {LIMITS.get(t, 67):.0f} | {sum(int(r.get('motionOver8ms', 0)) for r in group)} | "
            f"{turns} ({worst_turn:.0f}) | {max(int(r.get('maxFPS', 0)) for r in group)} | {load} | {'pass' if b1 else 'FAIL'} | {'pass' if b2 else 'FAIL'} |"
        )
    return out, bar1_fail, bar2_fail


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("source", type=Path)
    p.add_argument("--out", type=Path)
    p.add_argument("--expect", default="", help="FIXTURE/SHAPE[,...] the run asked for (tab-zoom-stress.sh: from --only)")
    a = p.parse_args()
    expected = [tuple(e.split("/", 1)) for e in a.expect.split(",") if "/" in e]
    all_rows, undriven, configs, crashed = collect(a.source)
    if not all_rows:
        print(f"tab-zoom-stress: no TABZOOM_BENCH lines in {a.source}", file=sys.stderr)
        return 2
    lines = [f"TABZOOM_BENCH {json.dumps(r, sort_keys=True)}" for r in all_rows]
    table, bar1_fail, bar2_fail = summary(all_rows)
    short = coverage(all_rows, configs, expected)
    driven = not undriven and not short and not crashed
    rates = sorted({int(r.get("maxFPS", 0)) for r in all_rows})
    nominal = sorted({float(r.get("nominalMs", 0)) for r in all_rows})
    verdict = (f"TABZOOM_BENCH_VERDICT reps={len(all_rows)} bar1_missed_reps={bar1_fail} bar2_late_reps={bar2_fail} "
               f"undriven_reps={len(undriven)} short_transitions={len(short)} crashed={len(crashed)} display_fps={rates} nominal_ms={nominal} "
               f"{'PASS' if bar1_fail == 0 and bar2_fail == 0 and driven else 'FAIL'}")
    notes = [f"TABZOOM_BENCH_UNDRIVEN {u.get('fixture')} {u.get('shape')} {u.get('t')} {u.get('variant')} rep {u.get('rep')}: "
             f"{str(u.get('why', '')).splitlines()[0] if u.get('why') else ''}" for u in undriven]
    notes += [f"TABZOOM_BENCH_CRASHED {c.get('fixture')} {c.get('shape')}: the app quit after {c.get('afterReps')} repetitions"
              + (f" ({c['exception']})" if c.get('exception') else "")
              for c in crashed]
    notes += [f"TABZOOM_BENCH_SHORT {s}" for s in short]
    print("\n".join(lines))
    print()
    print("\n".join(table))
    if notes:
        print("\n".join(notes))
    print(verdict)
    if a.out:
        a.out.mkdir(parents=True, exist_ok=True)
        (a.out / "bench.jsonl").write_text("\n".join(json.dumps(r, sort_keys=True) for r in all_rows) + "\n")
        (a.out / "report.md").write_text("\n".join(table) + "\n\n" + "".join(n + "\n" for n in notes) + "\n" + verdict + "\n")
    return 0 if bar1_fail == 0 and bar2_fail == 0 and driven else 1


if __name__ == "__main__":
    sys.exit(main())
