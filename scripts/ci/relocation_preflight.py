#!/usr/bin/env python3
"""Read-only audit of path-keyed guard rows after exact Rust/Swift file moves.

Run before compilation: python3 scripts/ci/relocation_preflight.py --base BASE --head HEAD
The report suggests review of existing rows, never changes a baseline or grants an allowance.
Pass --split-timeouts or --split-state-roots to compare changed guard sites.
Every proposed site transfer remains advisory; the original guards decide.
"""
from __future__ import annotations

import argparse
import bisect
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import io
import json
import os
import re
import subprocess
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STATE = "scripts/cmux-next/state-roots-baseline.tsv"
STATE_GUARD = "scripts/cmux-next/check-state-roots.sh"
TIMEOUT = "tests/short-timeout-allowlist.json"
REGULAR = {"100644", "100755"}


def git(repo: Path, *args: str) -> bytes:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                          check=True, timeout=30).stdout


def revision(repo: Path, ref: str) -> str:
    return git(repo, "rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()


def _read_git_blobs(repo: Path, specs: list[str]) -> dict[str, bytes]:
    """Read many `<ref>:<path>` blobs in a single `git cat-file --batch` subprocess."""
    if not specs:
        return {}
    unique = list(dict.fromkeys(specs))
    result = subprocess.run(
        ["git", "-C", str(repo), "cat-file", "--batch"],
        input=("\n".join(unique) + "\n").encode(),
        capture_output=True,
        check=True,
        timeout=60,
    )
    stream = io.BytesIO(result.stdout)
    blobs: dict[str, bytes] = {}
    for spec in unique:
        header = stream.readline().decode().split()
        if len(header) != 3 or header[1] != "blob" or not header[2].isdigit():
            raise ValueError(f"unexpected blob response for {spec}")
        size = int(header[2])
        data = stream.read(size)
        if len(data) != size or stream.read(1) != b"\n":
            raise ValueError(f"incomplete blob response for {spec}")
        blobs[spec] = data
    if stream.read(1):
        raise ValueError("unexpected trailing blob response")
    return blobs


def _parse_rows(state_bytes: bytes, timeout_bytes: bytes) -> dict:
    rows = {}
    for line in state_bytes.decode().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        path, count, classification, reason = line.split("\t", 3)
        key = (STATE, path, "")
        if key in rows or int(count) <= 0 or classification not in ("keep", "move") or not reason.strip():
            raise ValueError(f"invalid state-root row: {path}")
        rows[key] = {"count": int(count), "classification": classification, "reason": reason}
    for key, entry in json.loads(timeout_bytes)["allow"].items():
        path, pattern = key.rsplit(":", 1)
        if not pattern or type(entry["count"]) is not int or entry["count"] <= 0 or not entry["reason"].strip():
            raise ValueError(f"invalid timeout row: {key}")
        rows[TIMEOUT, path, pattern] = entry
    return rows


def read_rows(repo: Path, ref: str) -> dict:
    specs = [f"{ref}:{STATE}", f"{ref}:{TIMEOUT}"]
    blobs = _read_git_blobs(repo, specs)
    return _parse_rows(blobs[specs[0]], blobs[specs[1]])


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


def changed_blobs(repo: Path, base: str, head: str, *, changes_list=None) -> tuple[dict, dict]:
    """Use raw blob IDs instead of a heuristic rename pairing."""
    deleted, added = defaultdict(list), defaultdict(list)
    it = changes_list if changes_list is not None else source_changes(repo, base, head)
    for path, old_mode, new_mode, old_sha, new_sha, status in it:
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


def timeout_site_report(repo: Path, base: str, head: str, before: dict, after: dict,
                        *, changes_list=None) -> dict:
    """Compare changed sites using CI's scanner, never approve an allowance transfer."""
    spec = importlib.util.spec_from_file_location("relocation_timeout_scanner",
                                                  Path(__file__).with_name("check_short_timeouts.py"))
    scanner = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(scanner)
    changes = source_pairs(repo, base, head, lambda path: path.startswith(scanner.PATH_PREFIXES),
                           changes_list=changes_list)
    blobs = changed_source_blobs(repo, changes)
    return site_report(changes, blobs, lambda sha, path: scanner.scan_source(blobs.get(sha, ""), path),
                       before, after, TIMEOUT, "timeout")


def source_pairs(repo: Path, base: str, head: str, in_scope, *, changes_list=None) -> dict:
    changes = {}
    it = changes_list if changes_list is not None else source_changes(repo, base, head)
    for path, old_mode, new_mode, old_sha, new_sha, _ in it:
        if not in_scope(path):
            continue
        old = old_sha if old_mode in REGULAR else None
        new = new_sha if new_mode in REGULAR else None
        if old != new:
            changes[path] = (old, new)
    return changes


def changed_source_blobs(repo: Path, changes: dict) -> dict[str, str]:
    return read_source_blobs(repo, {sha for pair in changes.values() for sha in pair if sha})


def site_report(changes: dict, blobs: dict, scan, before: dict, after: dict,
                baseline: str, guard: str) -> dict:
    """Report exact changed scanner lines and preserve the evidence for review."""
    lost, gained = defaultdict(list), defaultdict(list)
    for path, (old, new) in sorted(changes.items()):
        old_text, new_text = blobs.get(old, ""), blobs.get(new, "")
        old_hits = Counter((hit["pattern"], hit["source"]) for hit in scan(old, path))
        new_hits = Counter((hit["pattern"], hit["source"]) for hit in scan(new, path))
        old_patterns, new_patterns = Counter(), Counter()
        for (pattern, _), count in old_hits.items():
            old_patterns[pattern] += count
        for (pattern, _), count in new_hits.items():
            new_patterns[pattern] += count
        old_lines = Counter(line.strip() for line in old_text.splitlines())
        new_lines = Counter(line.strip() for line in new_text.splitlines())
        for target, differences in ((lost, old_hits - new_hits), (gained, new_hits - old_hits)):
            for (pattern, source), count in differences.items():
                key = (baseline, path, pattern)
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
    return {"scope": f"changed Rust/Swift {guard} sites; matching scanner lines are candidates, not proof of a move",
            "changed_paths": len(changes), "unique_blobs": len(blobs), "findings": findings}


# These hashes cover only the guard's files() scope and matches() pipeline. The
# patterns themselves are read from Git. If either function changes, refuse the
# optional audit until its scope is reviewed; never execute historical shell code.
STATE_FUNCTIONS = {
    "files": "166ac90c6ea29ae2d4d0112812acddf0118d3d975b5cda5fd4ba0939e8c93793",
    "matches": "3065abae4eacc5cc1515265454651a25c247c8dfad5b302fcf2242abd15802ee",
}
STATE_SCOPES = (("cmux-tui/crates/", ".rs"), ("Packages/macOS/CmuxNext/", ".swift"),
                ("Packages/macOS/CmuxUpdater/", ".swift"))
STATE_EXCLUDED_DIRS = {"target", ".build", "tests", "Tests", "node_modules", "fixtures", "benches"}


def state_rules(text: str) -> tuple[str, str]:
    for name, expected in STATE_FUNCTIONS.items():
        match = re.search(r"^" + name + r"\(\) \{\n.*?^\}", text, re.M | re.S)
        if not match or hashlib.sha256(match.group().encode()).hexdigest() != expected:
            raise ValueError(f"state-root guard {name}() changed; review the audit scope")
    values = []
    for name in ("pattern", "comment"):
        matches = re.findall(r"^" + name + r"='([^'\n]*)'$", text, re.M)
        if len(matches) != 1 or not matches[0]:
            raise ValueError(f"state-root guard {name} assignment is unsupported")
        values.append(matches[0])
    return tuple(values)


def state_in_scope(path: str) -> bool:
    if path.endswith(("tests.rs", "Tests.swift")):
        return False
    if STATE_EXCLUDED_DIRS.intersection(path.split("/")[:-1]):
        return False
    return any(path.startswith(prefix) and path.endswith(suffix) for prefix, suffix in STATE_SCOPES)


def grep_lines(args: list[str], data: bytes) -> bytes:
    result = subprocess.run(["grep", *args], input=data, capture_output=True, timeout=30)
    if result.returncode not in (0, 1):
        result.check_returncode()
    return result.stdout


def state_hits(blobs: dict[str, str], pattern: str, comment: str) -> dict[str, list[dict]]:
    """Run the guard's POSIX ERE pipeline once over all distinct changed blobs."""
    chunks, ends, keys = [], [], []
    total = 0
    for sha, text in sorted(blobs.items()):
        if not text:
            continue
        if "\0" in text:
            raise ValueError(f"binary state-root source blob: {sha}")
        # Keep line contents, adding a delimiter only for a missing final LF.
        chunk = text if text.endswith("\n") else text + "\n"
        total += chunk.count("\n")
        chunks.append(chunk)
        ends.append(total)
        keys.append(sha)
    matched = grep_lines(["-nE", "-e", pattern], "".join(chunks).encode())
    visible = grep_lines(["-vE", "-e", "^[0-9]+:" + comment], matched)
    hits = defaultdict(list)
    for line in visible.split(b"\n"):
        if not line:
            continue
        number, _, source = line.partition(b":")
        index = bisect.bisect_left(ends, int(number))
        if index >= len(keys) or int(number) < 1:
            raise ValueError("state-root grep returned an invalid line number")
        hits[keys[index]].append({"pattern": "", "source": source.decode().strip()})
    return hits


def state_site_report(repo: Path, base: str, head: str, before: dict, after: dict,
                      *, changes_list=None, guard_blobs: tuple[bytes, bytes] | None = None) -> dict:
    if guard_blobs is None:
        specs = [f"{base}:{STATE_GUARD}", f"{head}:{STATE_GUARD}"]
        fetched = _read_git_blobs(repo, specs)
        old_guard, new_guard = fetched[specs[0]], fetched[specs[1]]
    else:
        old_guard, new_guard = guard_blobs
    old_rules = state_rules(old_guard.decode())
    new_rules = state_rules(new_guard.decode())
    if old_rules != new_rules:
        raise ValueError("state-root match expressions changed across the range; review separately")
    changes = source_pairs(repo, base, head, state_in_scope, changes_list=changes_list)
    blobs = changed_source_blobs(repo, changes)
    hits = state_hits(blobs, *old_rules)
    return site_report(changes, blobs, lambda sha, path: hits.get(sha, []),
                       before, after, STATE, "state-root")


def audit(repo: Path, base_ref: str, head_ref: str, *, split_timeouts: bool = False,
          split_state_roots: bool = False) -> dict:
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_base = pool.submit(revision, repo, base_ref)
        f_head = pool.submit(revision, repo, head_ref)
        base, head = f_base.result(), f_head.result()
    blob_specs = [f"{base}:{STATE}", f"{base}:{TIMEOUT}", f"{head}:{STATE}", f"{head}:{TIMEOUT}"]
    if split_state_roots:
        blob_specs.extend([f"{base}:{STATE_GUARD}", f"{head}:{STATE_GUARD}"])
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_changes = pool.submit(lambda: list(source_changes(repo, base, head)))
        f_blobs = pool.submit(_read_git_blobs, repo, blob_specs)
        changes_list = f_changes.result()
        meta_blobs = f_blobs.result()
    deleted, added = changed_blobs(repo, base, head, changes_list=changes_list)
    before = _parse_rows(meta_blobs[f"{base}:{STATE}"], meta_blobs[f"{base}:{TIMEOUT}"])
    after = _parse_rows(meta_blobs[f"{head}:{STATE}"], meta_blobs[f"{head}:{TIMEOUT}"])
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
    guard_blobs = (
        (meta_blobs[f"{base}:{STATE_GUARD}"], meta_blobs[f"{head}:{STATE_GUARD}"])
        if split_state_roots
        else None
    )
    if split_timeouts and split_state_roots:
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_timeout = pool.submit(timeout_site_report, repo, base, head, before, after, changes_list=changes_list)
            f_state = pool.submit(
                state_site_report, repo, base, head, before, after,
                changes_list=changes_list, guard_blobs=guard_blobs,
            )
            report["timeout_sites"] = f_timeout.result()
            report["state_root_sites"] = f_state.result()
    elif split_timeouts:
        report["timeout_sites"] = timeout_site_report(repo, base, head, before, after, changes_list=changes_list)
    elif split_state_roots:
        report["state_root_sites"] = state_site_report(
            repo, base, head, before, after, changes_list=changes_list, guard_blobs=guard_blobs
        )
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--split-timeouts", action="store_true", help="compare changed timeout sites using the CI scanner")
    parser.add_argument("--split-state-roots", action="store_true", help="compare changed literal state-root sites")
    args = parser.parse_args()
    try:
        result = audit(args.repo, args.base, args.head, split_timeouts=args.split_timeouts,
                       split_state_roots=args.split_state_roots)
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(2, f"relocation audit unavailable: {error}\n")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
