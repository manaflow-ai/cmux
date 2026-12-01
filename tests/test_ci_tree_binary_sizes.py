#!/usr/bin/env python3
"""scripts/ci/tree_binary_sizes.py against a local folder (--channel-dir): a binary that grew past the
threshold in one step of the channel is named and the check exits 1; small growth, a new binary and a
tree the channel already names exit 0; the old tree's sizes.json is read before its binaries; and a
binary that starts slower than the start budget is named."""
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts/ci/tree_binary_sizes.py")
A = "cmux-tui-acpmux-x86_64-unknown-linux-musl"
B = "cmux-tui-x86_64-unknown-linux-musl"
NEW = "cmux-tui-hook-x86_64-unknown-linux-musl"


def write(path, data, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    os.chmod(path, mode)


def run(t, key="new", extra=()):
    out = os.path.join(t, "sizes.json")
    p = subprocess.run([sys.executable, SCRIPT, "--assets-dir", os.path.join(t, "assets"), "--key", key,
                        "--commit", "c" * 40, "--channel-dir", os.path.join(t, "cdn"), "--out", out, *extra],
                       capture_output=True, text=True)
    with open(out) as f:
        return p.returncode, p.stdout, json.load(f)


def main():
    with tempfile.TemporaryDirectory() as t:
        mb = 1_000_000
        write(os.path.join(t, "assets", A), b"a" * (12 * mb))            # 10 -> 12 MB: over
        write(os.path.join(t, "assets", B), b"b" * (20 * mb + 100_000))  # 20 -> 20.1 MB: under both
        write(os.path.join(t, "assets", NEW), b"n" * mb)                 # not in the old tree
        write(os.path.join(t, "assets", A + ".sha256"), b"x")            # not a binary
        write(os.path.join(t, "cdn/tree/old", A), b"a" * (10 * mb))
        write(os.path.join(t, "cdn/tree/old", B), b"b" * (20 * mb))
        write(os.path.join(t, "cdn/channels/feat-cmux-next.json"),
              json.dumps({"key": "old", "commit": "0" * 40, "binaries": {}}).encode())

        code, stdout, report = run(t, extra=("--no-start",))
        assert code == 1, stdout
        want = f"{A} grew 2.00 MB (20.0%) in {'0' * 12}..{'c' * 12}: 10.0 -> 12.0 MB"
        assert report["over"] == [want], report["over"]
        assert sorted(report["binaries"]) == sorted([A, B, NEW]), report
        assert report["binaries"][B]["before_bytes"] == 20 * mb and "before_bytes" not in report["binaries"][NEW]
        assert "report only" in stdout and f"| {A} | 12.0 | 10.0 | +2.00 MB (+20.0%) |" in stdout, stdout

        # The old tree's own record is read before its binaries: it says acpmux was 12 MB already.
        write(os.path.join(t, "cdn/tree/old/sizes.json"), json.dumps({"binaries": {A: {"bytes": 12 * mb}}}).encode())
        code, stdout, report = run(t, extra=("--no-start",))
        assert code == 0 and report["over"] == [], stdout
        assert report["binaries"][B]["before_bytes"] == 20 * mb  # not in the record: its size is read

        # The channel names this very tree (a republish): nothing to compare, nothing over.
        code, stdout, report = run(t, key="old", extra=("--no-start",))
        assert code == 0 and report["before_key"] == "" and "before_bytes" not in report["binaries"][A], report

        # Start time: a program this runner runs is timed; one over the budget is named.
        write(os.path.join(t, "assets", "cmux-tui-slow"), b"#!/bin/sh\nsleep 0.2\n", 0o755)
        write(os.path.join(t, "assets", "cmux-tui-quick"), b"#!/bin/sh\nexit 0\n")  # no executable bit: an artifact
        # A file that is no program (and one with no executable bit) is skipped, not an error.
        code, stdout, report = run(t, key="old", extra=("--start-all",))
        assert code == 1, stdout
        assert len(report["over"]) == 1 and report["over"][0].startswith("cmux-tui-slow --version took"), report["over"]
        assert report["binaries"]["cmux-tui-quick"]["start_ms"] < 50 and "start_ms" not in report["binaries"][A], report
    print("ok")


if __name__ == "__main__":
    main()
