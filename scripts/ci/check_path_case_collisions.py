#!/usr/bin/env python3
"""Fail when two tracked paths differ only in letter case.

macOS checks out onto a case-insensitive disk, so `a/autoSize/x.ts` and `a/autosize/y.ts` land in one folder there
while Linux keeps two. TypeScript then sees one file under two names (TS1149, TS1261) and the Mac nightly's
typecheck fails after a Linux PR passed (2026-11-30: webviews/src/agent-session/acpmux/autosize next to autoSize).
This reads `git ls-files` (or paths on stdin with `-`) and lists every folder or file whose name collides.
"""
from __future__ import annotations

import subprocess
import sys
from collections import defaultdict


def collisions(paths: list[str]) -> list[list[str]]:
    seen: dict[str, set[str]] = defaultdict(set)
    for path in paths:
        parts = path.split("/")
        for i in range(1, len(parts) + 1):
            prefix = "/".join(parts[:i])
            seen[prefix.lower()].add(prefix)
    return sorted(sorted(names) for names in seen.values() if len(names) > 1)


def main(argv: list[str]) -> int:
    if argv[1:] == ["-"]:
        paths = [line.rstrip("\n") for line in sys.stdin if line.strip()]
    else:
        out = subprocess.run(["git", "ls-files", "-z"], check=True, capture_output=True).stdout
        paths = [p for p in out.decode("utf-8", "surrogateescape").split("\0") if p]
    found = collisions(paths)
    if not found:
        print(f"no tracked paths differ only in case ({len(paths)} paths)")
        return 0
    print("tracked paths that differ only in case (one folder on macOS's case-insensitive disk; pick one name):")
    for names in found:
        print("  " + "  |  ".join(names))
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
