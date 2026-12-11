#!/usr/bin/env python3
"""Record a compiled RC app checkpoint, without authorizing restore or signing.

The hash is over the unsigned tarball, not the enclosing Actions ZIP. A
consumer must authenticate the producer run/attempt and immutable Actions
artifact independently before trusting the receipt or extracting anything.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess


def arch_list(values):
    names = values.split()
    if not names or len(set(names)) != len(names) or set(names) - {"arm64", "x86_64"}:
        raise ValueError("expected distinct arm64 and/or x86_64 slices")
    return sorted(names)


def identity(ref, source_sha, run_id, attempt, arches, tui_key):
    if not ref.startswith("refs/heads/rc/") or ref == "refs/heads/rc/":
        raise ValueError("checkpoint requires an RC branch")
    for name, value in (("source SHA", source_sha), ("TUI key", tui_key)):
        if not re.fullmatch(r"[0-9a-f]{40}", value):
            raise ValueError(f"invalid {name}")
    if not all(re.fullmatch(r"[1-9][0-9]*", n) for n in (run_id, attempt)):
        raise ValueError("invalid run or attempt")
    return {
        "schema": 1, "track": "rc", "ref": ref, "source_sha": source_sha,
        "run_id": run_id, "attempt": attempt, "archs": arch_list(arches),
        "cmux_tui_key": tui_key,
    }


def payload_sha256(unsigned_tarball):
    sha = hashlib.sha256()
    for chunk in iter(lambda: unsigned_tarball.read(1024 * 1024), b""):
        sha.update(chunk)
    return sha.hexdigest()


def make_receipt(expected, checked_out_sha, actual_arches, bundled_key, unsigned_tarball):
    if checked_out_sha != expected["source_sha"]:
        raise ValueError("checkout SHA did not match frozen RC")
    if arch_list(actual_arches) != expected["archs"]:
        raise ValueError("app slices did not match RC compile plan")
    if bundled_key != expected["cmux_tui_key"]:
        raise ValueError("bundle TUI key did not match RC compile plan")
    return dict(expected, unsigned_tarball_sha256=payload_sha256(unsigned_tarball))


def verify_receipt(receipt, expected, unsigned_tarball):
    if receipt != dict(expected, unsigned_tarball_sha256=payload_sha256(unsigned_tarball)):
        raise ValueError("checkpoint metadata or payload did not match")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("ref", "source-sha", "run-id", "attempt", "arches", "tui-key"):
        parser.add_argument(f"--{arg}", required=True)
    for arg in ("app-executable", "tui-version", "unsigned-tarball", "out"):
        parser.add_argument(f"--{arg}", type=Path, required=True)
    args = parser.parse_args()
    try:
        expected = identity(args.ref, args.source_sha, args.run_id, args.attempt,
                            args.arches, args.tui_key)
        checkout = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
        slices = subprocess.check_output(["lipo", "-archs", str(args.app_executable)], text=True)
        keys = [line[4:] for line in args.tui_version.read_text().splitlines()
                if line.startswith("key=")]
        if len(keys) != 1:
            raise ValueError("expected exactly one TUI key in bundled version marker")
        with args.unsigned_tarball.open("rb") as payload:
            receipt = make_receipt(expected, checkout, slices, keys[0], payload)
        with args.out.open("x") as output:
            output.write(json.dumps(receipt, sort_keys=True) + "\n")
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"RC unsigned receipt: {exc}\n")


if __name__ == "__main__":
    main()
