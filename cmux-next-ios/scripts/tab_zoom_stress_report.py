#!/usr/bin/env python3
"""The tab transitions bench's report (tab-zoom-stress.sh): reads the `TABZOOM_BENCH` lines that
TabZoomStressUITests printed (an evidence.zip, or a folder holding its console logs), prints the
lines, a summary table per fixture, shape and transition, and the verdict on bars 1 and 2.

Exit 0: every repetition passed both bars. 1: a repetition missed a frame or started late.
2: no measurement found.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import zipfile
from collections import OrderedDict
from pathlib import Path

LINE = re.compile(r"TABZOOM_BENCH (\{.*\})\s*$")
LIMITS = {"T1": 34.0, "T2": 34.0, "T4": 34.0, "T5": 34.0, "T3": 67.0, "T6": 67.0, "T7": 67.0, "T8": 67.0}


def texts(source: Path):
    """Every text file in the evidence (zip members, files under a folder, or one log), as (name, text)."""
    if source.is_file() and not zipfile.is_zipfile(source):
        yield str(source), source.read_text(errors="replace")
        return
    if source.is_dir():
        for path in sorted(source.rglob("*")):
            if path.is_file() and path.suffix in (".log", ".txt", ".md", ".jsonl", ""):
                yield str(path), path.read_text(errors="replace")
        return
    with zipfile.ZipFile(source) as z:
        for name in sorted(z.namelist()):
            if name.endswith((".log", ".txt", ".md", ".jsonl")) or "console" in name or "stdout" in name:
                yield name, z.read(name).decode("utf-8", errors="replace")


def rows(source: Path) -> list[dict]:
    """The repetitions, once each (a line can be in a log and in its console copy)."""
    seen: OrderedDict[tuple, dict] = OrderedDict()
    for _, text in texts(source):
        for line in text.splitlines():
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
        b1 = all(judge(r)[0] for r in group)
        b2 = all(judge(r)[1] for r in group)
        bar1_fail += sum(1 for r in group if not judge(r)[0])
        bar2_fail += sum(1 for r in group if not judge(r)[1])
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
    a = p.parse_args()
    all_rows = rows(a.source)
    if not all_rows:
        print(f"tab-zoom-stress: no TABZOOM_BENCH lines in {a.source}", file=sys.stderr)
        return 2
    lines = [f"TABZOOM_BENCH {json.dumps(r, sort_keys=True)}" for r in all_rows]
    table, bar1_fail, bar2_fail = summary(all_rows)
    rates = sorted({int(r.get("maxFPS", 0)) for r in all_rows})
    nominal = sorted({float(r.get("nominalMs", 0)) for r in all_rows})
    verdict = (f"TABZOOM_BENCH_VERDICT reps={len(all_rows)} bar1_missed_reps={bar1_fail} bar2_late_reps={bar2_fail} "
               f"display_fps={rates} nominal_ms={nominal} {'PASS' if bar1_fail == 0 and bar2_fail == 0 else 'FAIL'}")
    print("\n".join(lines))
    print()
    print("\n".join(table))
    print(verdict)
    if a.out:
        a.out.mkdir(parents=True, exist_ok=True)
        (a.out / "bench.jsonl").write_text("\n".join(json.dumps(r, sort_keys=True) for r in all_rows) + "\n")
        (a.out / "report.md").write_text("\n".join(table) + "\n\n" + verdict + "\n")
    return 0 if bar1_fail == 0 and bar2_fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
