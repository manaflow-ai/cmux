#!/usr/bin/env python3
"""Run the worst-case input benches of scripts/measure/worst-case-inputs.md at HEAD and at a base ref.

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification". The class it catches is
#84160: a full rewrite went from 3.5 ms to 205 ms and nothing measured that input.

  worst-case-bench.py --base-ref REF [--paths-file FILE] [--row TEXT] [--repeats 3] [--ratio 2.0]

Each row of the table whose Paths match a path in FILE (every row without --paths-file) runs its Bench command
from the repository root at HEAD and in a detached worktree at REF: one warm-up, then --repeats timed runs, the
median of each side. The time is the last `worst-case-ms=<number>` the command prints, else its wall clock.
Red (exit 1) when head > ratio x base and head - base >= --min-delta-ms. A command that fails at the base (a
bench the change adds) or a row with `pending` is a notice. Exit 0 otherwise; 2 when the table cannot be read.
"""
from __future__ import annotations

import argparse
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

TABLE = "scripts/measure/worst-case-inputs.md"
METRIC = re.compile(r"worst-case-ms\s*[=:]\s*([0-9]+(?:\.[0-9]+)?)")
TICKED = re.compile(r"`([^`]+)`")


@dataclass
class Row:
    name: str
    paths: list[str]
    input: str
    command: str | None


def glob_regex(glob: str) -> re.Pattern:
    """ci/steps.toml globs: `**` crosses '/', `*` and `?` do not; a bare path covers itself and what is under it."""
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
        elif glob.startswith("**", i):
            out += ".*"
            i += 2
        elif glob[i] == "*":
            out += "[^/]*"
            i += 1
        elif glob[i] == "?":
            out += "[^/]"
            i += 1
        else:
            out += re.escape(glob[i])
            i += 1
    if not any(c in glob for c in "*?"):
        out += "(?:/.*)?"
    return re.compile("^" + out + "$")


def parse(text: str) -> list[Row]:
    rows, header = [], None
    for line in text.splitlines():
        if not line.startswith("|"):
            header = None if not line.strip() else header
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if header is None:
            if "Bench command" in cells:
                header = cells
            continue
        if all(set(c) <= set("-: ") for c in cells):
            continue
        cell = dict(zip(header, cells))
        command_cell = cell.get("Bench command", "")
        ticked = TICKED.findall(command_cell)
        rows.append(Row(name=cell.get("Fast path", "?"),
                        paths=TICKED.findall(cell.get("Paths", "")),
                        input=cell.get("Input", ""),
                        command=ticked[0] if ticked else None))
    return rows


def matches(row: Row, paths: list[str] | None) -> bool:
    if paths is None:
        return True
    patterns = [glob_regex(p) for p in row.paths]
    return any(p.match(path) for p in patterns for path in paths)


def measure(command: str, cwd: Path, timeout: int) -> float:
    """One run's milliseconds; raises RuntimeError when the command fails."""
    started = time.monotonic()
    proc = subprocess.run(["bash", "-c", command], cwd=cwd, capture_output=True, text=True, timeout=timeout)
    wall = (time.monotonic() - started) * 1000
    if proc.returncode != 0:
        tail = "\n".join((proc.stdout + proc.stderr).splitlines()[-15:])
        raise RuntimeError(f"exit {proc.returncode}\n{tail}")
    found = METRIC.findall(proc.stdout + proc.stderr)
    return float(found[-1]) if found else wall


def series(command: str, cwd: Path, repeats: int, timeout: int) -> float:
    measure(command, cwd, timeout)  # warm-up: builds, caches, JIT
    return statistics.median(measure(command, cwd, timeout) for _ in range(repeats))


def base_worktree(root: Path, ref: str) -> Path:
    path = Path(tempfile.mkdtemp(prefix="worst-case-base-"))
    subprocess.run(["git", "worktree", "add", "--detach", "--force", str(path), ref], cwd=root, check=True,
                   capture_output=True)
    # The base benches import the same packages: reuse the head's installs instead of a second install.
    for rel in ("webviews/node_modules", "node_modules"):
        if (root / rel).is_dir() and not (path / rel).exists() and (path / rel).parent.is_dir():
            os.symlink(root / rel, path / rel)
    return path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base-ref", required=True)
    parser.add_argument("--paths-file")
    parser.add_argument("--row", help="only rows whose Fast path contains this text")
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--ratio", type=float, default=2.0)
    parser.add_argument("--min-delta-ms", type=float, default=1.0)
    parser.add_argument("--timeout", type=int, default=300, help="seconds per command run")
    parser.add_argument("--needs-bun", action="store_true", help="print whether a matched row's bench runs bun")
    args = parser.parse_args(argv)

    root = Path(subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                               check=True).stdout.strip())
    try:
        rows = parse((root / TABLE).read_text(encoding="utf-8"))
    except OSError as error:
        print(f"worst-case: cannot read {TABLE}: {error}")
        return 2
    paths = None
    if args.paths_file:
        paths = [p.strip() for p in Path(args.paths_file).read_text().splitlines() if p.strip()]
    selected = [r for r in rows if matches(r, paths) and (not args.row or args.row in r.name)]
    if args.needs_bun:
        print("true" if any(r.command and re.search(r"(^|[\s;&|(])(bun|bunx)\s", r.command) for r in selected)
              else "false")
        return 0
    print("### Worst-case inputs (red when head > {:g}x base)\n".format(args.ratio))
    if not selected:
        print(f"No row of {TABLE} matches this change.")
        return 0
    print("| Fast path | Input | base ms | head ms | ratio | verdict |")
    print("|---|---|---|---|---|---|")
    red, base = [], None
    try:
        for row in selected:
            if not row.command:
                print(f"| {row.name} | {row.input} | | | | pending (no bench yet) |")
                continue
            try:
                head_ms = series(row.command, root, args.repeats, args.timeout)
            except (RuntimeError, subprocess.TimeoutExpired) as error:
                print(f"| {row.name} | {row.input} | | | | head failed |")
                print(f"\n```\n{error}\n```\n", file=sys.stderr)
                red.append(f"{row.name}: the bench fails at head")
                continue
            if base is None:
                base = base_worktree(root, args.base_ref)
            try:
                base_ms = series(row.command, base, args.repeats, args.timeout)
            except (RuntimeError, subprocess.TimeoutExpired):
                print(f"| {row.name} | {row.input} | - | {head_ms:.2f} | | no base (new bench?): notice |")
                continue
            ratio = head_ms / base_ms if base_ms > 0 else float("inf")
            bad = ratio > args.ratio and head_ms - base_ms >= args.min_delta_ms
            verdict = "RED" if bad else "ok"
            print(f"| {row.name} | {row.input} | {base_ms:.2f} | {head_ms:.2f} | {ratio:.2f}x | {verdict} |")
            if bad:
                red.append(f"{row.name}: {base_ms:.2f} -> {head_ms:.2f} ms ({ratio:.1f}x) on {row.input}")
    finally:
        if base is not None:
            subprocess.run(["git", "worktree", "remove", "--force", str(base)], cwd=root, capture_output=True)
    for line in red:
        print(f"::error title=Worst-case input::{line}", file=sys.stderr)
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main())
