#!/usr/bin/env python3
"""Emit commit-to-commit changed paths for advisory build-key replay.

Default output is a JSON array for build-key-replay.py --changes-json.
--report includes the exact resolved commits and conservative graph-change
hints. The trace must come from the selected baseline; this helper cannot
prove that, cover working-tree edits, or establish cache compatibility.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys


def git(repo: Path, *args: str) -> bytes:
    env = dict(os.environ, GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0")
    return subprocess.run(
        ["git", "--no-replace-objects", "-C", str(repo), *args],
        env=env, capture_output=True, check=True, timeout=30,
    ).stdout


def resolve(repo: Path, ref: str) -> str:
    sha = git(repo, "rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode("ascii").strip()
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", sha):
        raise ValueError("invalid resolved commit")
    return sha


def compare(repo: Path, before: str, after: str) -> dict:
    before, after = resolve(repo, before), resolve(repo, after)
    raw = git(repo, "diff", "--raw", "-z", "--no-abbrev", "--no-renames",
              "--no-ext-diff", "--no-textconv", "--no-relative", "--ignore-submodules=none",
              before, after, "--")
    entries = raw.split(b"\0")
    if entries.pop() or len(entries) % 2:
        raise ValueError("incomplete raw diff")
    changes, graph_hints = set(), set()
    for metadata, name in zip(entries[::2], entries[1::2]):
        fields = metadata.split()
        if len(fields) != 5 or not fields[0].startswith(b":") or fields[4] not in (b"A", b"D", b"M", b"T"):
            raise ValueError("unexpected raw diff entry")
        old_mode, new_mode = fields[0][1:], fields[1]
        path = os.fsdecode(name)
        if not path or path.startswith("/") or ".." in path.split("/"):
            raise ValueError("unexpected repository path")
        normalized = "$ROOT/" + path
        changes.add(normalized)
        p = PurePosixPath(path)
        if (old_mode != new_mode or b"160000" in (old_mode, new_mode)
                or p.name in ("Cargo.toml", "Cargo.lock", "rust-toolchain", "rust-toolchain.toml", "build.rs")
                or ".cargo" in p.parts):
            graph_hints.add(normalized)
    return {"baseline_commit": before, "target_commit": after,
            "changes": sorted(changes), "graph_change_hints": sorted(graph_hints),
            "scope": "commit-trees-only", "advisory_only": True}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", help="commit that produced the prior trace")
    parser.add_argument("after", help="target commit")
    parser.add_argument("--repo", type=Path, default=Path("."))
    parser.add_argument("--report", action="store_true", help="include commit provenance and graph-change hints")
    args = parser.parse_args()
    try:
        report = compare(args.repo, args.before, args.after)
    except (OSError, ValueError, UnicodeError, subprocess.SubprocessError):
        print("build-key-git-changes: cannot resolve or compare complete commit trees", file=sys.stderr)
        return 2
    print(json.dumps(report if args.report else report["changes"], sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
