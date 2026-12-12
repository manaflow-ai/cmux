#!/usr/bin/env python3
"""Read-only test ownership review for exact Rust and NEXT Swift source moves.

Run with --base BASE --head HEAD before compiling. Test hints, manifest
ownership and explicit filter references are evidence, not proof of execution.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import tomllib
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


def routes(repo: Path, rev: str) -> tuple[list[dict], set[str]]:
    tier = json.loads(MOVE.git(repo, "show", f"{rev}:{TIER}"))["entries"]
    linux = set()
    for line in MOVE.git(repo, "show", f"{rev}:{LINUX}").decode().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        package, targets, _ = line.split()
        if package == SWIFT.rstrip("/"):
            linux.update(targets.split(","))
    return tier, linux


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


def audit(repo: Path, base_ref: str, head_ref: str) -> dict:
    base, head = MOVE.revision(repo, base_ref), MOVE.revision(repo, head_ref)
    deleted, added = MOVE.changed_blobs(repo, base, head)
    pairs = [(identity[0], old[0], added[identity][0]) for identity, old in sorted(deleted.items())
             if len(old) == 1 and len(added.get(identity, [])) == 1
             and in_scope(old[0]) and in_scope(added[identity][0])]
    ambiguous = [{"blob": identity[0], "old_paths": sorted(old), "new_paths": sorted(added[identity])}
                 for identity, old in sorted(deleted.items()) if identity in added
                 and (len(old) != 1 or len(added[identity]) != 1)
                 and any(in_scope(path) for path in old + added[identity])]
    old_owners = manifest_owners(repo, base, {old for _, old, _ in pairs})
    new_owners = manifest_owners(repo, head, {new for _, _, new in pairs})
    blobs = MOVE.read_source_blobs(repo, {sha for sha, _, _ in pairs})
    old_tier, old_linux = routes(repo, base)
    new_tier, new_linux = routes(repo, head)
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
    return {"base": base, "head": head, "exact_source_moves": len(pairs), "ambiguous_source_moves": ambiguous, "findings": findings,
            "scope": "unique byte-identical moves; Cargo manifest or committed Swift graph ownership; explicit named filters only, not executed test coverage",
            "verify": ["cargo test -p <destination crate>", "python3 scripts/ci/swift_test_coverage.py"]}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    args = parser.parse_args()
    try:
        report = audit(args.repo, args.base, args.head)
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(2, f"test ownership audit unavailable: {error}\n")
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
