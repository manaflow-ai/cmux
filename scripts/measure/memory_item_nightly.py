#!/usr/bin/env python3
"""What a hibernated item costs acpmux and cmux-tui, once a day: today's build against the one of the last good run.

Leo, 2026-11-22 (ask-5b56389121): "i also want us to keep pursuing the ability to have infinite tabs and
workspaces and s*** without getting starved of cpu/ram". This was the step `memory-per-item` of every base leg and
post-merge batch, which built both sides each time and gave one verdict in 97 runs on 2026-12-25.

memory-per-item-nightly.yml builds today's side once (infinite-items-linux.sh build-only, a glibc build), keeps it as
its artifact, and takes yesterday's from the last good run's. Both run in turn on this one machine, REPEAT times each,
through infinite-items.py, and memory_gate.py judges. The published (musl) binaries are no use here: one of them
against itself spread 0.29 to 1.09 MB an item, the glibc build 0.06. 200 items, not the step's 100: most of the number
at 100 is what the daemons take once, whatever the count (2.09 MB an item at 50, 1.19 at 100, 0.71 at 200), and one
build against itself spread 0.07 there and 0.02 to 0.03 at 200, in the same time.

    memory_item_nightly.py --after DIR [--before DIR] [--repeat 3] [--counts 200] [--enforce]

DIR holds acpmux, cmux-tui, cmux-tui-host and `commit`. With no whole build in --before (the first run, an artifact
that is gone) today's runs against itself: the spread a verdict has to beat, and no verdict on growth.
Exit 0: flat, or grew without --enforce (a warning); 1: grew with --enforce; 2: no data.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import memory_gate  # noqa: E402

BINARIES = ("acpmux", "cmux-tui", "cmux-tui-host")
METRIC = "infinite_items.n*.mb_per_item"


def build_commit(folder: Path | None) -> str | None:
    """The commit of a whole build in `folder`, else None. An artifact drops the executable bit, so it is put back."""
    if folder is None or not all((folder / name).is_file() for name in (*BINARIES, "commit")):
        return None
    for name in BINARIES:
        (folder / name).chmod(0o755)
    return (folder / "commit").read_text().strip() or None


def measure(arms: dict[str, Path], repeat: int, counts: str, days: int, extra: list[str], log: Path) -> None:
    """The arms in turn, so a slow stretch of the machine hits both; every line goes to stdout and to `log`."""
    harness = Path(__file__).resolve().parent / "infinite-items.py"
    with log.open("w") as out:
        for i in range(1, repeat + 1):
            for arm, folder in arms.items():
                proc = subprocess.Popen(
                    [sys.executable, str(harness), "--acpmux", str(folder / "acpmux"), "--tui", str(folder / "cmux-tui"),
                     "--counts", counts, "--days", str(days), *extra],
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
                for line in proc.stdout:
                    line = f"{arm} r{i} {line}"
                    out.write(line)
                    print(line, end="", flush=True)
                if proc.wait():
                    print(f"::warning title=memory per item::{arm} r{i} ended {proc.returncode}", flush=True)


def report(log: Path, before: str, after: str, tolerance: float, floor: float, enforce: bool, itself: bool,
           counts: str) -> int:
    with log.open(errors="replace") as lines:
        state, judged = memory_gate.verdict(memory_gate.parse(lines), METRIC, tolerance, floor)
    text = memory_gate.render(state, judged, True)
    title = f"### Memory per hibernated item: `{before[:12]}` against `{after[:12]}`" + (" (one build against itself)" if itself else "")
    print(f"{title}\n\n{text}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(f"{title}\n\n{text}\n")
    if state == "no-data":
        return 2
    if state == "grew" and not itself:
        level = "error" if enforce else "warning"
        print(f"::{level} title=memory per item grew::a hibernated item costs more at {after[:12]} than at {before[:12]}; find "
              f"the commit with python3 scripts/measure/memory_bisect.py --good {before} --bad {after} "
              f"--counts {counts} --metric infinite_items.n{counts}.mb_per_item")
        return 1 if enforce else 0
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--after", type=Path, required=True, help="today's build")
    p.add_argument("--before", type=Path, help="the build to compare with")
    p.add_argument("--repeat", type=int, default=3)
    p.add_argument("--counts", default="200")
    p.add_argument("--days", type=int, default=1)
    p.add_argument("--tolerance", type=float, default=0.10)
    p.add_argument("--floor-mb", type=float, default=0.05)
    p.add_argument("--enforce", action="store_true", help="growth fails the run instead of warning")
    p.add_argument("extra", nargs="*", help="arguments for infinite-items.py, after --")
    args = p.parse_args(argv)
    head = build_commit(args.after)
    if not head:
        print(f"::error title=memory per item::no data: {args.after} holds no whole build")
        return 2
    base = build_commit(args.before)
    itself = base is None
    print(f"MEMORY_ITEM base={base or 'none: today against itself'} head={head} repeat={args.repeat} counts={args.counts}",
          flush=True)
    if base == head:
        print("MEMORY_GATE verdict=flat (the last good run measured this commit: nothing new)")
        return 0
    with tempfile.TemporaryDirectory(prefix="memory-item-") as tmp:
        log = Path(tmp) / "log"
        measure({"BEFORE": args.after if itself else args.before, "AFTER": args.after}, args.repeat, args.counts, args.days,
                args.extra, log)
        return report(log, base or head, head, args.tolerance, args.floor_mb, args.enforce, itself, args.counts)


if __name__ == "__main__":
    sys.exit(main())
