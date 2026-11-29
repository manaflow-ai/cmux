#!/usr/bin/env python3
"""GitHub's hashFiles() for a job whose expressions cannot see its checkout.

A job on a runner slot (cmuxterm-hq build-fleet/runner-slots, RFD 0030) runs its
steps on a granted Mac while the runner evaluates expressions on the slot host,
whose workspace has no checkout, so hashFiles() there matches nothing. This
computes the same digest from a step on the Mac: sha256 over the concatenated
sha256 digests of each named regular file, in argument order (the runner's
glob-hash: literal paths are searched in pattern order, directories and missing
paths are skipped), and an empty string when no file matched.

    hash_files.py PATH... [--github-output FILE]   # writes hash=<hex>
"""

from __future__ import annotations

import argparse
import hashlib
import os
import sys


def hash_files(paths: list[str]) -> str:
    result = hashlib.sha256()
    count = 0
    for path in paths:
        if not os.path.isfile(path):
            continue
        digest = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                digest.update(chunk)
        result.update(digest.digest())
        count += 1
    return result.hexdigest() if count else ""


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("paths", nargs="+")
    parser.add_argument("--github-output")
    args = parser.parse_args(argv)
    value = hash_files(args.paths)
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as out:
            out.write(f"hash={value}\n")
    print(value)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
