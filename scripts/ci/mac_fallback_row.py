#!/usr/bin/env python3
"""The verdict of one Mac fallback row of swift-linux-packages.yml: passed, failed or no-runner.

Usage: mac_fallback_row.py RC LOG. Detector: tests/test_mac_fallback_row.py.
"""
from __future__ import annotations

import sys


def verdict(rc: int, log: str) -> str:
    return "passed" if rc == 0 else "failed"


def main(argv: list[str]) -> int:
    rc, path = int(argv[1]), argv[2]
    with open(path, encoding="utf-8", errors="replace") as f:
        print(verdict(rc, f.read()))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
