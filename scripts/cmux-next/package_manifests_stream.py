#!/usr/bin/env python3
"""Prints REPO's tracked Package.swift manifests as `path\\ncontents` for each, in git's order: what
`swift package dump-package` reads, so base-autofix-repair.sh's manifests_key hashes it (git hash-object --stdin)
to tell whether the package-dump job's dump is REPO's. Exits 1 when REPO tracks no manifest.

Usage: package_manifests_stream.py REPO
"""
# guard-inputs: **/Package.swift **/Package@swift-*.swift
import subprocess
import sys


def main() -> int:
    root = sys.argv[1]
    listed = subprocess.run(["git", "-C", root, "ls-files", "-z", "--", "*Package.swift", "*Package@swift-*.swift"],
                            check=True, capture_output=True).stdout
    files = [name for name in listed.split(b"\0") if name]
    if not files:
        return 1
    out = sys.stdout.buffer
    for name in files:
        out.write(name + b"\n")
        with open(root.encode() + b"/" + name, "rb") as handle:
            out.write(handle.read())
    out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
