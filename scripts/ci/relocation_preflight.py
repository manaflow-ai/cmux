#!/usr/bin/env python3
"""Read-only audit of path-keyed guard rows after exact Rust/Swift file moves.

Run before compilation: python3 scripts/ci/relocation_preflight.py --base BASE --head HEAD
The report suggests review of existing rows, never changes a baseline or grants an allowance.
Edited/split files and duplicate blob matches require manual review; the original guards decide.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STATE = "scripts/cmux-next/state-roots-baseline.tsv"
TIMEOUT = "tests/short-timeout-allowlist.json"
REGULAR = {"100644", "100755"}


def git(repo: Path, *args: str) -> bytes:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                          check=True, timeout=30).stdout


def revision(repo: Path, ref: str) -> str:
    return git(repo, "rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()


def read_rows(repo: Path, ref: str) -> dict:
    rows = {}
    for line in git(repo, "show", f"{ref}:{STATE}").decode().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        path, count, classification, reason = line.split("\t", 3)
        key = (STATE, path, "")
        if key in rows or int(count) <= 0 or classification not in ("keep", "move") or not reason.strip():
            raise ValueError(f"invalid state-root row: {path}")
        rows[key] = {"count": int(count), "classification": classification, "reason": reason}
    for key, entry in json.loads(git(repo, "show", f"{ref}:{TIMEOUT}"))["allow"].items():
        path, pattern = key.rsplit(":", 1)
        if not pattern or type(entry["count"]) is not int or entry["count"] <= 0 or not entry["reason"].strip():
            raise ValueError(f"invalid timeout row: {key}")
        rows[TIMEOUT, path, pattern] = entry
    return rows


def changed_blobs(repo: Path, base: str, head: str) -> tuple[dict, dict]:
    """Use raw blob IDs instead of a heuristic rename pairing."""
    fields = git(repo, "diff", "--raw", "-z", "--no-abbrev", "--no-renames", "--no-ext-diff",
                 base, head, "--").split(b"\0")
    deleted, added = defaultdict(list), defaultdict(list)
    if fields[-1] or (len(fields) - 1) % 2:
        raise ValueError("incomplete raw Git diff")
    for meta, raw_path in zip(fields[:-1:2], fields[1::2]):
        old_mode, new_mode, old_sha, new_sha, status = meta.decode().removeprefix(":").split()
        path = os.fsdecode(raw_path)
        suffix = Path(path).suffix
        if suffix not in (".rs", ".swift"):
            continue
        if status == "D" and old_mode in REGULAR:
            deleted[old_sha, suffix].append(path)
        elif status == "A" and new_mode in REGULAR:
            added[new_sha, suffix].append(path)
    return deleted, added


def audit(repo: Path, base_ref: str, head_ref: str) -> dict:
    base, head = revision(repo, base_ref), revision(repo, head_ref)
    deleted, added = changed_blobs(repo, base, head)
    before, after = read_rows(repo, base), read_rows(repo, head)
    rows_by_path = defaultdict(list)
    for key, entry in before.items():
        rows_by_path[key[1]].append((key, entry))
    findings = []
    for identity, old_paths in sorted(deleted.items()):
        candidates = sorted(added.get(identity, []))
        for old in sorted(old_paths):
            for key, original in rows_by_path[old]:
                source_row = after.get(key)
                if len(old_paths) != 1 or len(candidates) != 1:
                    if source_row is not None:
                        findings.append({"baseline": key[0], "old": old, "pattern": key[2],
                                         "candidates": candidates, "old_blob": identity[0],
                                         "status": "review_unresolved", "original": original})
                    continue
                new = candidates[0]
                dest_row = after.get((key[0], new, key[2]))
                if source_row == original and dest_row is None:
                    status = "stale_path"
                elif source_row is None and dest_row == original:
                    status = "row_transferred"
                else:
                    status = "review_rows"
                findings.append({"baseline": key[0], "old": old, "new": new, "pattern": key[2],
                                 "blob": identity[0], "status": status, "original": original,
                                 "old_row_at_head": source_row, "new_row_at_head": dest_row})
    return {"base": base, "head": head, "scope": "exact deleted/added Rust and Swift blobs; advisory only",
            "findings": findings,
            "verify": ["bash scripts/cmux-next/check-state-roots.sh --strict-rows",
                       "python3 scripts/ci/check_short_timeouts.py"]}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    args = parser.parse_args()
    try:
        result = audit(args.repo, args.base, args.head)
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(2, f"relocation audit unavailable: {error}\n")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
