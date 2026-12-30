#!/usr/bin/env python3
"""Read-only test ownership review for exact Rust and NEXT Swift source moves.

Run with --base BASE --head HEAD before compiling. Test hints, manifest
ownership and explicit filter references are evidence, not proof of execution.
Pass --split-tests to review common test declarations moving between changed files.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
import re
import subprocess
import tomllib
from collections import Counter, defaultdict
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[2]
RUST = "cmux-tui/crates/"
SWIFT = "Packages/macOS/CmuxNext/"
GRAPH = SWIFT + "ci-target-graph.json"
TIER = "scripts/cmux-next/fast-tier.json"
LINUX = "scripts/ci/swift-linux-packages.txt"
SPEC = importlib.util.spec_from_file_location("relocation_preflight", Path(__file__).with_name("relocation_preflight.py"))
MOVE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOVE)
TEST_ATTRIBUTE = re.compile(r"^\s*(?:#\s*\[\s*(?:\w+::)*test\b|#\s*\[\s*cfg\s*\([^\n]*\btest\b|@Test\b)", re.M)


def in_scope(path: str) -> bool:
    return (path.startswith(RUST) and path.endswith(".rs")) or (path.startswith(SWIFT) and path.endswith(".swift"))


def test_hint(path: str, text: str) -> bool:
    name = PurePosixPath(path).name
    return (any(part in ("tests", "Tests") or part.endswith("_tests") for part in path.split("/")[:-1])
            or name.endswith(("_tests.rs", "Tests.swift")) or name == "tests.rs"
            or bool(TEST_ATTRIBUTE.search(text)))


def manifest_owners(repo: Path, rev: str, paths: set[str]) -> dict[str, dict]:
    owners = {}
    rust_paths = [p for p in paths if p.startswith(RUST)]
    if rust_paths:
        wanted = {str(parent / "Cargo.toml") for path in rust_paths for parent in PurePosixPath(path).parents
                  if str(parent).startswith(RUST)}
        raw = MOVE.git(repo, "--literal-pathspecs", "ls-tree", "-r", "-z", rev, "--", *sorted(wanted))
        manifests = {}
        for entry in raw.split(b"\0"):
            if entry:
                meta, path = entry.split(b"\t", 1)
                mode, kind, sha = meta.decode().split()
                if kind == "blob" and mode in MOVE.REGULAR:
                    manifests[os.fsdecode(path)] = sha
        blobs = MOVE.read_source_blobs(repo, set(manifests.values()))
        names = {path: tomllib.loads(blobs[sha]).get("package", {}).get("name") for path, sha in manifests.items()}
        for path in rust_paths:
            for parent in PurePosixPath(path).parents:
                manifest = str(parent / "Cargo.toml")
                if manifest in names and names[manifest]:
                    owners[path] = {"kind": "cargo", "name": names[manifest], "manifest": manifest}
                    break
    if any(path.startswith(SWIFT) for path in paths):
        targets = json.loads(MOVE.git(repo, "show", f"{rev}:{GRAPH}"))["targets"]
        for path in sorted(p for p in paths if p.startswith(SWIFT)):
            matches = [(name, entry) for name, entry in targets.items()
                       if entry["path"] and path.startswith(entry["path"].rstrip("/") + "/")]
            if len(matches) > 1:
                owners[path] = {"kind": "ambiguous", "names": sorted(name for name, _ in matches)}
            elif matches:
                name, entry = matches[0]
                owners[path] = {"kind": "swift", "name": name, "target_kind": entry["kind"], "path": entry["path"]}
    return owners


def _parse_routes(tier_bytes: bytes, linux_bytes: bytes) -> tuple[list[dict], set[str]]:
    tier = json.loads(tier_bytes)["entries"]
    linux = set()
    for line in linux_bytes.decode().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        package, targets, _ = line.split()
        if package == SWIFT.rstrip("/"):
            linux.update(targets.split(","))
    return tier, linux


def routes(repo: Path, rev: str) -> tuple[list[dict], set[str]]:
    specs = [f"{rev}:{TIER}", f"{rev}:{LINUX}"]
    blobs = MOVE._read_git_blobs(repo, specs)
    return _parse_routes(blobs[specs[0]], blobs[specs[1]])


def explicit_routes(owner: dict | None, tier: list[dict], linux: set[str]) -> dict:
    if not owner or owner["kind"] == "ambiguous":
        return {"fast_tier": [], "linux_test_target": None}
    if owner["kind"] == "cargo":
        selected = [e for e in tier if e["kind"] == "cargo" and e.get("path") == "cmux-tui"
                    and e.get("package") == owner["name"]]
    else:
        # Swift suite-name filters cannot be resolved reliably from a target name.
        selected = [e for e in tier if e["kind"] == "swift" and e.get("package") == SWIFT.rstrip("/")
                    and (e.get("filter", "").split(".", 1)[0].split("/", 1)[0] == owner["name"])]
    return {"fast_tier": [{"name": e["name"], "filter": e.get("filter")} for e in selected],
            "linux_test_target": owner["name"] in linux if owner["kind"] == "swift" else None}


RUST_TAG = re.compile(r"^[ \t]*(#\[[ \t]*(?:\w+::)*test(?:[ \t]*\([^\n]*?\))?[ \t]*\])[ \t]*")
SWIFT_TAG = re.compile(r"^[ \t]*(@Test\b(?:[ \t]*\([^\n]*?\))?)[ \t]*")
RUST_FN = re.compile(r"^[ \t]*(?:(?:pub(?:\([^()\n]*\))?|async|unsafe)[ \t]+)*fn[ \t]+([A-Za-z_]\w*)[ \t]*\(")
SWIFT_FN = re.compile(r"^[ \t]*(?:(?:public|private|fileprivate|internal|package|static|class|mutating|nonisolated)[ \t]+)*func[ \t]+([A-Za-z_]\w*)[ \t]*\(")


def declarations(path: str, text: str, mask) -> list[dict]:
    """Recognize common single-line test attributes and function headers.

    This is intentionally a lexical hint, not an AST or a test identity.
    Preserve original attribute/header spelling, and ignore masked comments
    and strings. Multi-line attributes and complex signatures are out of scope.
    """
    rust = path.endswith(".rs")
    tag, function = (RUST_TAG, RUST_FN) if rust else (SWIFT_TAG, SWIFT_FN)
    raw_lines = text.split("\n")
    pending = []
    found = []
    for number, (raw, line) in enumerate(zip(raw_lines, mask(text).split("\n")), 1):
        match = tag.match(line)
        if match:
            pending.append(raw[:match.end()].strip())
            raw, line = raw[match.end():], line[match.end():]
        if not pending:
            continue
        if not line.strip():
            continue
        if (rust and line.strip().startswith("#[") and line.strip().endswith("]")) or (
                not rust and line.strip().startswith("@") and "func " not in line):
            pending.append(raw.strip())
            continue
        fn = function.match(line)
        if fn and ")" in line[fn.end():]:
            brace = line.find("{", fn.end())
            header = raw[:brace].strip() if brace != -1 else raw.strip()
            found.append({"name": fn.group(1), "line": number, "attributes": pending, "header": header})
        pending = []
    return found


def declaration_report(repo: Path, base: str, head: str, pairs: list, old_tier: list,
                       old_linux: set, new_tier: list, new_linux: set, *, changes_list=None) -> dict:
    """Review test declarations moving between changed files, not just renames."""
    spec = importlib.util.spec_from_file_location("relocation_test_mask", Path(__file__).with_name("check_short_timeouts.py"))
    scanner = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(scanner)
    changes = {}
    it = changes_list if changes_list is not None else MOVE.source_changes(repo, base, head)
    for path, old_mode, new_mode, old_sha, new_sha, _ in it:
        if in_scope(path):
            old = old_sha if old_mode in MOVE.REGULAR else None
            new = new_sha if new_mode in MOVE.REGULAR else None
            if old != new:
                changes[path] = (old, new)
    blobs = MOVE.read_source_blobs(repo, {sha for pair in changes.values() for sha in pair if sha})
    inventory = [defaultdict(list), defaultdict(list)]
    parsed = {}
    for path, pair in sorted(changes.items()):
        suffix = PurePosixPath(path).suffix
        for side, sha in enumerate(pair):
            if sha is None:
                continue
            cache_key = (suffix, sha)
            if cache_key not in parsed:
                parsed[cache_key] = declarations(path, blobs[sha], scanner._mask)
            for site in parsed[cache_key]:
                inventory[side][suffix, site["name"]].append({**site, "path": path})
    exact_pairs = {(old, new) for _, old, new in pairs}
    findings = []
    for suffix, name in sorted(inventory[0].keys() | inventory[1].keys()):
        before, after = (side.get((suffix, name), []) for side in inventory)
        if Counter(s["path"] for s in before) == Counter(s["path"] for s in after):
            continue
        if not before or not after:
            status = "unmatched_gain" if after else "unmatched_loss"
        elif len(before) != 1 or len(after) != 1:
            status = "review_ambiguous"
        else:
            a, b = before[0], after[0]
            if (a["path"], b["path"]) in exact_pairs:
                continue  # already covered by the byte-identical file report
            if (a["attributes"], a["header"]) != (b["attributes"], b["header"]):
                status = "review_changed_header"
            else:
                status = "candidate_declaration_move"
        findings.append({"language": "rust" if suffix == ".rs" else "swift", "name": name,
                         "status": status, "before": before, "after": after})
    before_paths = {site["path"] for row in findings for site in row["before"]}
    after_paths = {site["path"] for row in findings for site in row["after"]}
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_before = pool.submit(manifest_owners, repo, base, before_paths)
        f_after = pool.submit(manifest_owners, repo, head, after_paths)
        owners_by_side = {"before": f_before.result(), "after": f_after.result()}
    for side, tier, linux in (("before", old_tier, old_linux), ("after", new_tier, new_linux)):
        owners = owners_by_side[side]
        for row in findings:
            for site in row[side]:
                site["owner"] = owners.get(site["path"])
                site["routes"] = explicit_routes(site["owner"], tier, linux)
    return {"changed_paths": len(changes), "unique_blobs": len(blobs), "findings": findings,
            "scope": "common lexical test declarations in changed Rust/NEXT Swift blobs; header matches are review candidates, not proof of body identity or executed coverage"}


def audit(repo: Path, base_ref: str, head_ref: str, *, split_tests: bool = False) -> dict:
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_base = pool.submit(MOVE.revision, repo, base_ref)
        f_head = pool.submit(MOVE.revision, repo, head_ref)
        base, head = f_base.result(), f_head.result()
    route_specs = [f"{base}:{TIER}", f"{base}:{LINUX}", f"{head}:{TIER}", f"{head}:{LINUX}"]
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_changes = pool.submit(lambda: list(MOVE.source_changes(repo, base, head)))
        f_routes = pool.submit(MOVE._read_git_blobs, repo, route_specs)
        changes_list = f_changes.result()
        route_blobs = f_routes.result()
    deleted, added = MOVE.changed_blobs(repo, base, head, changes_list=changes_list)
    pairs = [(identity[0], old[0], added[identity][0]) for identity, old in sorted(deleted.items())
             if len(old) == 1 and len(added.get(identity, [])) == 1
             and in_scope(old[0]) and in_scope(added[identity][0])]
    ambiguous = [{"blob": identity[0], "old_paths": sorted(old), "new_paths": sorted(added[identity])}
                 for identity, old in sorted(deleted.items()) if identity in added
                 and (len(old) != 1 or len(added[identity]) != 1)
                 and any(in_scope(path) for path in old + added[identity])]
    with ThreadPoolExecutor(max_workers=3) as pool:
        f_old_owners = pool.submit(manifest_owners, repo, base, {old for _, old, _ in pairs})
        f_new_owners = pool.submit(manifest_owners, repo, head, {new for _, _, new in pairs})
        f_blobs = pool.submit(MOVE.read_source_blobs, repo, {sha for sha, _, _ in pairs})
        old_owners = f_old_owners.result()
        new_owners = f_new_owners.result()
        blobs = f_blobs.result()
    old_tier, old_linux = _parse_routes(route_blobs[f"{base}:{TIER}"], route_blobs[f"{base}:{LINUX}"])
    new_tier, new_linux = _parse_routes(route_blobs[f"{head}:{TIER}"], route_blobs[f"{head}:{LINUX}"])
    findings = []
    for sha, old, new in pairs:
        was, now = old_owners.get(old), new_owners.get(new)
        if not (test_hint(old, blobs[sha]) or test_hint(new, blobs[sha])
                or any(o and o.get("target_kind") == "test" for o in (was, now))):
            continue
        if not was or not now or any(o["kind"] == "ambiguous" for o in (was, now)):
            status = "review_unresolved_owner"
        elif was == now:
            status = "same_owner"
        else:
            status = "review_owner_change"
        findings.append({"old": old, "new": new, "blob": sha, "status": status,
                         "before": was, "after": now,
                         "before_routes": explicit_routes(was, old_tier, old_linux),
                         "after_routes": explicit_routes(now, new_tier, new_linux)})
    report = {"base": base, "head": head, "exact_source_moves": len(pairs), "ambiguous_source_moves": ambiguous, "findings": findings,
            "scope": "unique byte-identical moves; Cargo manifest or committed Swift graph ownership; explicit named filters only, not executed test coverage",
            "verify": ["cargo test -p <destination crate>", "python3 scripts/ci/swift_test_coverage.py"]}
    if split_tests:
        report["declaration_sites"] = declaration_report(
            repo, base, head, pairs, old_tier, old_linux, new_tier, new_linux, changes_list=changes_list
        )
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--split-tests", action="store_true", help="review relocated common test declarations")
    args = parser.parse_args()
    try:
        report = audit(args.repo, args.base, args.head, split_tests=args.split_tests)
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(2, f"test ownership audit unavailable: {error}\n")
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
