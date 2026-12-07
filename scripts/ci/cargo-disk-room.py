#!/usr/bin/env python3
"""cargo-disk-room.py: make room on the disk that holds cargo's target dir before a build.

A fast-checks slot's disk is small, and a debug Rust test build at -j2 died with "No space left on device" (runs
47678376512 and 47680304968, 2026-12-06) on a target dir earlier jobs had filled. Incremental state is what a cold CI
build never reuses and what grows fastest, so it goes first; when free space is still under the floor, the whole target
dir goes (a cold build, but one that finishes). Free space is read from the nearest existing parent of the target dir.

  CARGO_TARGET_DIR              the target dir (default: RUNNER_TEMP/fast-checks-cache/target)
  CARGO_DISK_ROOM_GIB           free GiB wanted before the build (default 25); incremental is pruned below it
  CARGO_DISK_ROOM_HARD_GIB      free GiB under which the whole target dir goes (default 12)
Prints one `cargo-disk-room:` line either way (the detector). Always exits 0: a failed prune never fails the job.
"""
from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

GIB = 1 << 30


def free_gib(path: Path) -> float:
    p = path
    while not p.exists() and p != p.parent:
        p = p.parent
    return shutil.disk_usage(p).free / GIB


def number(name: str, default: float) -> float:
    try:
        return float(os.environ.get(name, default))
    except ValueError:
        return default


def make_room(target: Path, want: float, hard: float) -> str:
    before = free_gib(target)
    if before >= want:
        return f"cargo-disk-room: {before:.1f} GiB free at {target}, nothing pruned"
    action = "incremental"
    shutil.rmtree(target / "debug" / "incremental", ignore_errors=True)
    after = free_gib(target)
    if after < hard:
        shutil.rmtree(target, ignore_errors=True)
        action = "whole target dir"
        after = free_gib(target)
    return f"cargo-disk-room: {before:.1f} GiB free at {target}, pruned {action}, {after:.1f} GiB free now"


def main() -> int:
    target = os.environ.get("CARGO_TARGET_DIR")
    if not target:
        temp = os.environ.get("RUNNER_TEMP")
        if not temp:
            print("cargo-disk-room: no CARGO_TARGET_DIR or RUNNER_TEMP, nothing to do")
            return 0
        target = str(Path(temp, "fast-checks-cache", "target"))
    try:
        print(make_room(Path(target), number("CARGO_DISK_ROOM_GIB", 25), number("CARGO_DISK_ROOM_HARD_GIB", 12)), flush=True)
    except OSError as exc:
        print(f"cargo-disk-room: {exc}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
