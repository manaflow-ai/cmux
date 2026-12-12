#!/usr/bin/env python3
"""Warn (never fail) when a pull request grows a workflow file by more than 5,000 bytes.

tests/test_ci_workflow_file_size.py fails a workflow over 480,000 bytes, but it fails whichever pull
request happens to cross the line, often hours after the ones that did the growing: nightly.yml went
490,649 -> 479,328 (#80393) at 10:48 on 2026-12-11 and was back at 483,877, red on base, by 13:00 the
same day. This names the pull request that adds the bytes while it is open, as a GitHub warning
annotation on the file, so its author moves a script to scripts/ci/ or a job to its own workflow then.

Usage: workflow_growth_warn.py BASE_SHA [--pr N] [--threshold BYTES]. Prints one `::warning` line per
workflow that grew past the threshold and always exits 0 (a missing base is a notice, not an error).
"""
from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = ".github/workflows"
THRESHOLD = 5_000
GUARD = 480_000
GITHUB_LIMIT = 512_000


def base_sizes(base: str, root: pathlib.Path) -> dict[str, int] | None:
    """Byte size of every workflow file at BASE, or None when BASE is not readable here."""
    listing = subprocess.run(
        ["git", "ls-tree", "-l", base, f"{WORKFLOWS}/"],
        cwd=root,
        capture_output=True,
        text=True,
    )
    if listing.returncode != 0:
        return None
    sizes: dict[str, int] = {}
    for line in listing.stdout.splitlines():
        meta, _, path = line.partition("\t")
        parts = meta.split()
        if len(parts) == 4 and parts[1] == "blob" and parts[3].isdigit():
            sizes[path] = int(parts[3])
    return sizes


def head_name(root: pathlib.Path) -> str:
    """The pull request's head commit: HEAD^2 of a pull request merge commit, else HEAD."""
    for rev in ("HEAD^2", "HEAD"):
        done = subprocess.run(
            ["git", "rev-parse", "--short=12", "--verify", "-q", rev],
            cwd=root,
            capture_output=True,
            text=True,
        )
        if done.returncode == 0 and done.stdout.strip():
            return f"head {done.stdout.strip()}"
    return "this change"


def findings(base: dict[str, int], root: pathlib.Path, pr: str, threshold: int) -> list[str]:
    who = f"#{pr.lstrip('#')}" if pr else head_name(root)
    out = []
    for path in sorted((root / WORKFLOWS).glob("*.y*ml")):
        rel = path.relative_to(root).as_posix()
        head = path.stat().st_size
        grew = head - base.get(rel, 0)
        if grew > threshold:
            out.append(
                f"::warning file={rel},title=workflow grew {grew:,} bytes::{rel} grew {grew:,} bytes in {who} "
                f"({base.get(rel, 0):,} -> {head:,}; tests/test_ci_workflow_file_size.py fails at {GUARD:,}, "
                f"GitHub refuses {GITHUB_LIMIT:,}). Move long run: scripts to scripts/ci/, write a repeated "
                f"value once as a YAML anchor, or move a job to its own workflow, in this pull request."
            )
    return out


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("base", nargs="?", default="")
    parser.add_argument("--pr", default="")
    parser.add_argument("--threshold", type=int, default=THRESHOLD)
    parser.add_argument("--root", type=pathlib.Path, default=ROOT)
    args = parser.parse_args(argv)
    if not args.base:
        print("No base revision for this event; workflow growth check skipped.")
        return 0
    base = base_sizes(args.base, args.root)
    if base is None:
        print(f"::notice title=workflow growth::base {args.base} is not readable here; growth check skipped")
        return 0
    lines = findings(base, args.root, args.pr, args.threshold)
    for line in lines:
        print(line)
    if not lines:
        print(f"No workflow grew more than {args.threshold:,} bytes against {args.base[:12]}.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
