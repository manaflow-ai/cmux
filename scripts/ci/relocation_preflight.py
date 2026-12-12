#!/usr/bin/env python3
"""Read-only audit of path-keyed guard rows after exact Rust/Swift file moves.

Run before compilation: python3 scripts/ci/relocation_preflight.py --base BASE --head HEAD
The report suggests review of existing rows, never changes a baseline or grants an allowance.
Pass --split-timeouts to compare changed timeout sites with the existing CI scanner.
Every proposed site transfer remains advisory; the original guards decide.
"""
from __future__ import annotations

import argparse
import importlib.util
import io
import json
import os
import subprocess
from collections import Counter, defaultdict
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


def source_changes(repo: Path, base: str, head: str):
    """Read exact old/new source blob IDs from one raw Git diff."""
    fields = git(repo, "diff", "--raw", "-z", "--no-abbrev", "--no-renames", "--no-ext-diff",
                 base, head, "--").split(b"\0")
    if fields[-1] or (len(fields) - 1) % 2:
        raise ValueError("incomplete raw Git diff")
    for meta, raw_path in zip(fields[:-1:2], fields[1::2]):
        old_mode, new_mode, old_sha, new_sha, status = meta.decode().removeprefix(":").split()
        path = os.fsdecode(raw_path)
        if Path(path).suffix in (".rs", ".swift"):
            yield path, old_mode, new_mode, old_sha, new_sha, status


def changed_blobs(repo: Path, base: str, head: str) -> tuple[dict, dict]:
    """Use raw blob IDs instead of a heuristic rename pairing."""
    deleted, added = defaultdict(list), defaultdict(list)
    for path, old_mode, new_mode, old_sha, new_sha, status in source_changes(repo, base, head):
        suffix = Path(path).suffix
        if status == "D" and old_mode in REGULAR:
            deleted[old_sha, suffix].append(path)
        elif status == "A" and new_mode in REGULAR:
            added[new_sha, suffix].append(path)
    return deleted, added


def read_source_blobs(repo: Path, shas: set[str]) -> dict[str, str]:
    """Read each distinct changed blob once, without a process per file."""
    if not shas:
        return {}
    ordered = sorted(shas)
    result = subprocess.run(["git", "-C", str(repo), "cat-file", "--batch"],
                            input=("\n".join(ordered) + "\n").encode(), capture_output=True,
                            check=True, timeout=60)
    stream = io.BytesIO(result.stdout)
    blobs = {}
    for sha in ordered:
        header = stream.readline().decode().split()
        if len(header) != 3 or header[:2] != [sha, "blob"]:
            raise ValueError(f"unexpected blob response for {sha}")
        size = int(header[2])
        data = stream.read(size)
        if len(data) != size or stream.read(1) != b"\n":
            raise ValueError(f"incomplete blob response for {sha}")
        blobs[sha] = data.decode("utf-8")
    if stream.read(1):
        raise ValueError("unexpected trailing blob response")
    return blobs


def timeout_site_report(repo: Path, base: str, head: str, before: dict, after: dict) -> dict:
    """Compare changed sites using CI's scanner, never approve an allowance transfer."""
    spec = importlib.util.spec_from_file_location("relocation_timeout_scanner",
                                                  Path(__file__).with_name("check_short_timeouts.py"))
    scanner = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(scanner)
    changes = {}
    for path, old_mode, new_mode, old_sha, new_sha, _ in source_changes(repo, base, head):
        if not path.startswith(scanner.PATH_PREFIXES):
            continue
        old = old_sha if old_mode in REGULAR else None
        new = new_sha if new_mode in REGULAR else None
        if old != new:
            changes[path] = (old, new)
    blobs = read_source_blobs(repo, {sha for pair in changes.values() for sha in pair if sha})
    lost, gained = defaultdict(list), defaultdict(list)
    for path, (old, new) in sorted(changes.items()):
        old_text, new_text = blobs.get(old, ""), blobs.get(new, "")
        old_hits = Counter((hit["pattern"], hit["source"]) for hit in scanner.scan_source(old_text, path))
        new_hits = Counter((hit["pattern"], hit["source"]) for hit in scanner.scan_source(new_text, path))
        old_patterns, new_patterns = Counter(), Counter()
        for (pattern, _), count in old_hits.items():
            old_patterns[pattern] += count
        for (pattern, _), count in new_hits.items():
            new_patterns[pattern] += count
        old_lines = Counter(line.strip() for line in old_text.splitlines())
        new_lines = Counter(line.strip() for line in new_text.splitlines())
        for target, differences in ((lost, old_hits - new_hits), (gained, new_hits - old_hits)):
            for (pattern, source), count in differences.items():
                key = (TIMEOUT, path, pattern)
                target[pattern, source].append({
                    "path": path, "count": count,
                    "site_before": old_hits[pattern, source], "site_after": new_hits[pattern, source],
                    "text_before": old_lines[source], "text_after": new_lines[source],
                    "pattern_before": old_patterns[pattern], "pattern_after": new_patterns[pattern],
                    "row_before": before.get(key), "row_after": after.get(key),
                })
    findings = []
    for pattern, source in sorted(lost.keys() | gained.keys()):
        losses, gains = lost[pattern, source], gained[pattern, source]
        if not losses or not gains:
            status = "unmatched_gain" if gains else "unmatched_loss"
        elif len(losses) != 1 or len(gains) != 1 or losses[0]["count"] != 1 or gains[0]["count"] != 1:
            status = "review_ambiguous"
        else:
            a, b = losses[0], gains[0]
            if (a["site_before"], a["site_after"], b["site_before"], b["site_after"]) != (1, 0, 0, 1):
                status = "review_ambiguous"
            elif (a["text_before"], a["text_after"], b["text_before"], b["text_after"]) != (1, 0, 0, 1):
                status = "review_context"
            elif not a["row_before"] or a["row_before"]["count"] != a["pattern_before"]:
                status = "review_baseline"
            else:
                status = "candidate_transfer"
        findings.append({"pattern": pattern, "source": source, "status": status,
                         "losses": losses, "gains": gains})
    return {"scope": "changed Rust/Swift timeout sites; matching scanner lines are candidates, not proof of a move",
            "changed_paths": len(changes), "unique_blobs": len(blobs), "findings": findings}


def audit(repo: Path, base_ref: str, head_ref: str, *, split_timeouts: bool = False) -> dict:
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
    report = {"base": base, "head": head, "scope": "exact deleted/added Rust and Swift blobs; advisory only",
            "findings": findings,
            "verify": ["bash scripts/cmux-next/check-state-roots.sh --strict-rows",
                       "python3 scripts/ci/check_short_timeouts.py"]}
    if split_timeouts:
        report["timeout_sites"] = timeout_site_report(repo, base, head, before, after)
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--split-timeouts", action="store_true", help="compare changed timeout sites using the CI scanner")
    args = parser.parse_args()
    try:
        result = audit(args.repo, args.base, args.head, split_timeouts=args.split_timeouts)
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(2, f"relocation audit unavailable: {error}\n")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
