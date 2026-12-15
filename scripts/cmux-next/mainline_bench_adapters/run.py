#!/usr/bin/env python3
"""Run bench commands N times and write mainline-bench/v1 JSONL rows (the median of the runs).

    python3 scripts/cmux-next/mainline_bench_adapters/run.py --format rust --runs 5 \\
        --out .mainline-bench/rust.jsonl --prefix rust.chat_markdown \\
        --cmd 'cd cmux-tui && cargo bench -q -p cmux-chat-markdown --bench parse'

Rounds are interleaved: round 1 runs every --cmd once, then round 2, so a burst of host load
lands on every command alike. Each run's output (stdout and stderr) goes through the --format
parser (parsers.py); a metric's row is:

    {"metric", "value": median of its runs, "p50": same, "p95": nearest-rank p95 of the runs,
     "n": runs that reported it, "unit", "better"}

p95 is the spread between runs of one commit, the noise a change-point detector compares a step
against. A run that exits non-zero still counts its parsed metrics; a command that yields no
metric in any run fails the invocation (exit 1), so a broken bench is a red suite, not a silent gap.
"""

from __future__ import annotations

import argparse
import json
import math
import statistics
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from mainline_bench_adapters.parsers import PARSERS, Sample  # noqa: E402


def p95(values: list[float]) -> float:
    ordered = sorted(values)
    return ordered[max(0, math.ceil(0.95 * len(ordered)) - 1)]


def aggregate(runs: list[dict[str, Sample]], prefix: str = "") -> list[dict]:
    """One row per metric over the runs' samples (pure)."""
    values: dict[str, list[float]] = {}
    first: dict[str, Sample] = {}
    for run in runs:
        for name, sample in run.items():
            values.setdefault(name, []).append(sample.value)
            first.setdefault(name, sample)
    rows = []
    for name in sorted(values):
        vs = values[name]
        median = statistics.median(vs)
        rows.append(
            {
                "metric": f"{prefix}.{name}" if prefix else name,
                "value": round(median, 6),
                "p50": round(median, 6),
                "p95": round(p95(vs), 6),
                "n": len(vs),
                "unit": first[name].unit,
                "better": first[name].better,
            }
        )
    return rows


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--format", required=True, choices=sorted(PARSERS))
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--out", required=True)
    ap.add_argument("--prefix", action="append", default=[], help="one per --cmd (or one for all)")
    ap.add_argument("--cmd", action="append", required=True, help="bash, from the repo root")
    ap.add_argument("--append", action="store_true", help="append to --out instead of replacing it")
    ap.add_argument("--timeout-s", type=float, default=600)
    ap.add_argument("--raw-dir", help="keep each run's output here (round-R.cmd-I.txt), for debugging and fixtures")
    args = ap.parse_args(argv)
    if len(args.prefix) not in (0, 1, len(args.cmd)):
        ap.error("give one --prefix, or one per --cmd")
    prefixes = args.prefix * len(args.cmd) if len(args.prefix) == 1 else (args.prefix or [""] * len(args.cmd))

    parse = PARSERS[args.format]
    per_cmd: list[list[dict[str, Sample]]] = [[] for _ in args.cmd]
    for round_index in range(args.runs):
        for i, cmd in enumerate(args.cmd):
            start = time.monotonic()
            try:
                proc = subprocess.run(
                    ["bash", "-c", cmd], capture_output=True, text=True, timeout=args.timeout_s
                )
                text, code = proc.stdout + "\n" + proc.stderr, proc.returncode
            except subprocess.TimeoutExpired as exc:
                text = (exc.stdout or b"").decode(errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
                code = "timeout"
            samples = parse(text)
            if args.raw_dir:
                raw = Path(args.raw_dir)
                raw.mkdir(parents=True, exist_ok=True)
                (raw / f"round-{round_index + 1}.cmd-{i + 1}.txt").write_text(text)
            per_cmd[i].append(samples)
            print(
                f"mainline-bench: round {round_index + 1}/{args.runs} cmd {i + 1}: {len(samples)} metrics, "
                f"exit {code}, {time.monotonic() - start:.1f} s",
                file=sys.stderr,
            )
            if not samples:
                print("\n".join(text.splitlines()[-15:]), file=sys.stderr)

    rows: list[dict] = []
    failed = False
    for i, runs in enumerate(per_cmd):
        cmd_rows = aggregate(runs, prefixes[i])
        if not cmd_rows:
            print(f"mainline-bench: no metric from: {args.cmd[i]}", file=sys.stderr)
            failed = True
        rows.extend(cmd_rows)
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("a" if args.append else "w") as fh:
        for row in rows:
            fh.write(json.dumps(row, sort_keys=True) + "\n")
    print(f"mainline-bench: {len(rows)} rows -> {out}", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
