#!/usr/bin/env python3
"""The verdict of one Mac fallback row of swift-linux-packages.yml: passed, failed or no-runner.

Usage: mac_fallback_row.py RC LOG. A nonzero row whose log is only ci-client's queue lines ("still queued
after N min", no step output, no final "step ID STATE on WORKER" line), or the job's own "not run:" line, ran
nothing: no runner took it, so it has no Mac verdict. Anything else nonzero is a Mac failure.
Detector: tests/test_mac_fallback_row.py.
"""
from __future__ import annotations

import re
import sys

ENDED = re.compile(r"^cmux-ci: step [0-9a-f]+ [a-z_]+ on ")


def verdict(rc: int, log: str) -> str:
    if rc == 0:
        return "passed"
    lines = [line for line in log.splitlines() if line.strip()]
    if lines and lines[0].startswith("not run:"):
        return "no-runner"
    queued = any("still queued after" in line for line in lines)
    ran = any(not line.startswith("cmux-ci:") or ENDED.match(line) for line in lines)
    return "no-runner" if queued and not ran else "failed"


def main(argv: list[str]) -> int:
    rc, path = int(argv[1]), argv[2]
    with open(path, encoding="utf-8", errors="replace") as f:
        print(verdict(rc, f.read()))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
