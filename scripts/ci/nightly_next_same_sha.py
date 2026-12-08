#!/usr/bin/env python3
"""Confirm the resolved NEXT build source is current in every required appcast."""
from __future__ import annotations

import argparse
import os

from nightly_version import Refused, SOURCE, published_source


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sha")
    args = parser.parse_args()
    base = os.environ.get("NIGHTLY_NEXT_FEED_BASE", "").rstrip("/")
    feeds = os.environ.get("NIGHTLY_FEEDS", "").split()
    if not (SOURCE.fullmatch(args.sha) and base and feeds):
        return 1
    try:
        return 0 if all(published_source(f"{base}/{feed}") == args.sha for feed in feeds) else 1
    except (Refused, ValueError):
        # No proof of publication. The original build or retry can proceed.
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
