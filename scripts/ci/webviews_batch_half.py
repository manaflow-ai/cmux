#!/usr/bin/env python3
"""Halve a post-merge batch's react-apps-check matrix (ci-web.yml, Pick the react-apps-check shards).

Keeps shard 1 (the shard-independent checks) and the shards 2..N whose parity matches the run number's, so two
consecutive batch runs cover every shard. Prints the kept matrix as JSON; prints nothing when the matrix is not
a list of {"shard": int, ...} entries, so the caller keeps the whole matrix.
"""
from __future__ import annotations

import argparse
import json
import sys


def halve(matrix: list[dict], run_number: int) -> list[dict]:
    parity = run_number % 2
    return [e for e in matrix if int(e["shard"]) == 1 or int(e["shard"]) % 2 == parity]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--run-number", type=int, required=True)
    ap.add_argument("--matrix", required=True)
    a = ap.parse_args(argv)
    try:
        matrix = json.loads(a.matrix)
        kept = halve(matrix, a.run_number)
    except (ValueError, TypeError, KeyError):
        return 1
    if not isinstance(matrix, list) or not kept:
        return 1
    print(json.dumps(kept, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
