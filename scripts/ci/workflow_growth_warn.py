#!/usr/bin/env python3
"""Warn on workflow growth over 5,000 bytes or leaving under 3,000 bytes of guard room.

tests/test_ci_workflow_file_size.py fails a workflow over 480,000 bytes, but it fails whichever pull
request happens to cross the line, often hours after the ones that did the growing: nightly.yml went
490,649 -> 479,328 (#80393) at 10:48 on 2026-12-11 and was back at 483,877, red on base, by 13:00 the
same day. This names the pull request that adds the bytes while it is open, as a GitHub warning
annotation on the file, so its author moves a script to scripts/ci/ or a job to its own workflow then.

Usage: workflow_growth_warn.py BASE_SHA [--pr N] [--threshold BYTES]. Prints one `::warning` line per
growing workflow that meets either condition. A missing base is a notice.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = ".github/workflows"
THRESHOLD = 5_000
LOW_ROOM = 3_000
GUARD = 480_000  # tests/test_ci_workflow_file_size.py


def base_sizes(base: str, root: pathlib.Path) -> dict[str, int] | None:
    """Byte size of every workflow file at BASE, or None when BASE is not readable here."""
    listing = subprocess.run(["git", "ls-tree", "-lz", "--end-of-options", base, "--", f"{WORKFLOWS}/"],
                             cwd=root, capture_output=True, text=True, errors="surrogateescape")
    if listing.returncode != 0:
        return None
    sizes: dict[str, int] = {}
    for line in listing.stdout.split("\0"):
        meta, _, path = line.partition("\t")
        parts = meta.split()
        if len(parts) == 4 and parts[1] == "blob" and parts[3].isdigit():
            sizes[path] = int(parts[3])
    return sizes


def head_name(root: pathlib.Path) -> str:
    """The pull request's head commit: HEAD^2 of a pull request merge commit, else HEAD."""
    done = subprocess.run(["git", "log", "-1", "--format=%P%n%H", "HEAD"], cwd=root,
                          capture_output=True, text=True)
    if done.returncode == 0:
        lines = done.stdout.splitlines()
        parents = lines[0].split() if lines else []
        head_sha = lines[1].strip() if len(lines) > 1 else ""
        if len(parents) >= 2 and parents[1]:
            return f"head {parents[1][:12]}"
        if head_sha:
            return f"head {head_sha[:12]}"
    return "this change"


def byte_count(n: int) -> str:
    return f"{n:,} byte" if n == 1 else f"{n:,} bytes"


def escape(text: str) -> str:
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def findings(base: dict[str, int], root: pathlib.Path, pr: str, threshold: int,
             *, committed: dict[str, int] | None = None, who: str | None = None) -> list[str]:
    if committed is None or (who is None and not pr):
        if pr:
            who = f"#{pr.lstrip('#')}"
            if committed is None:
                committed = base_sizes("HEAD", root) or {}
        elif committed is None and who is None:
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_who = pool.submit(head_name, root)
                f_committed = pool.submit(base_sizes, "HEAD", root)
                who = f_who.result()
                committed = f_committed.result() or {}
        else:
            if who is None:
                who = head_name(root)
            if committed is None:
                committed = base_sizes("HEAD", root) or {}
    elif who is None:
        who = f"#{pr.lstrip('#')}" if pr else head_name(root)
    # A CI checkout can contain generated or overlaid files. Attribute small
    # increases only to the two Git trees, including the tested merge on HEAD.
    out = []
    paths = set(committed) | {p.relative_to(root).as_posix() for p in (root / WORKFLOWS).glob("*.y*ml")}
    for rel in sorted(paths):
        if not rel.endswith((".yml", ".yaml")):
            continue
        before = base.get(rel, 0)
        head = committed.get(rel, 0)
        committed_growth = head - before
        if not (committed_growth > 0 and (committed_growth > threshold or GUARD - head < LOW_ROOM)):
            # Keep the existing large-delta check for local, uncommitted files.
            path = root / rel
            if not path.is_file():
                continue
            head = path.stat().st_size
            if head - before <= max(0, threshold):
                continue
        grew = byte_count(head - before)
        room = GUARD - head
        remaining = f"{byte_count(room)} left" if room >= 0 else f"{byte_count(-room)} over"
        filename = escape(rel).replace(",", "%2C").replace(":", "%3A")
        out.append(
            f"::warning file={filename},title=workflow grew {grew}::{escape(rel)} grew {grew} in {escape(who)} "
            f"({before:,} -> {head:,}, {remaining} at the {GUARD:,}-byte guard). "
            "Move a long script to scripts/ci/ or share repeated YAML with anchors.")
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
    with ThreadPoolExecutor(max_workers=3 if not args.pr else 2) as pool:
        f_base = pool.submit(base_sizes, args.base, args.root)
        f_head = pool.submit(base_sizes, "HEAD", args.root)
        f_who = None if args.pr else pool.submit(head_name, args.root)
        base = f_base.result()
        if base is None:
            print(f"::notice title=workflow growth::base {args.base} is not readable here; growth check skipped")
            return 0
        committed = f_head.result() or {}
        who = f"#{args.pr.lstrip('#')}" if args.pr else f_who.result()
    lines = findings(base, args.root, args.pr, args.threshold, committed=committed, who=who)
    for line in lines:
        print(line)
    if not lines:
        print(f"No workflow grew more than {args.threshold:,} bytes or grew into the final "
              f"{LOW_ROOM:,} bytes against {args.base[:12]}.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
