#!/usr/bin/env python3
"""Fail when a cmux-tui crate embeds a file that the tree key does not cover.

The published cmux-tui binary is reused by every commit with the same tree key
(scripts/ci/cmux_tui_tree_key.py over scripts/cmux-next/cmux-tui-tree-inputs.txt).
A file that a crate compiles in with include_str!/include_bytes! but that the key
does not cover lets a commit that changes only that file reuse a binary built
from the old file (cx-t3e5, 2026-10-08: plans/cmux-next/action-surfaces.json,
schemas/*, skills/cmux-browser/*). This check resolves every embed in
cmux-tui/**/*.rs (a literal path, concat!(env!("CARGO_MANIFEST_DIR"), ...), or a
concat! whose first literal names a directory, across lines) and requires each
target to lie under a `tree` or `gitlink` input or to be a `blob` input.
OUT_DIR embeds are the crate's own build output; build.rs files are skipped (the
code they generate embeds build outputs). An embed form it cannot resolve fails.

Only crates a tree binary can contain are checked: the dependency closure, in
cmux-tui/Cargo.lock, of the packages the tree publishes or daemon-tests
(PUBLISHED_ROOTS, every package the other-workspace tree binaries' lockfiles
list, and every package holding a cmux_next_ test). A workspace
crate outside it never reaches the tree, so covering its embeds only rebuilds
the tree for nothing: cmux-theme-tokens embeds the design-tokens.json every
Swift design change edits (#21785). Crates of other workspaces (no Cargo.lock
entry) and every crate when a lock is missing or names no root stay checked.

Usage: check_cmux_tui_tree_inputs.py [--root DIR]   (exit 1 lists what to add)
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

CALL = re.compile(r"include_(?:str|bytes)!\s*\(", re.S)
LITERAL = re.compile(r'\s*"([^"]+)"\s*\)', re.S)
MANIFEST_DIR = re.compile(r'\s*concat!\s*\(\s*env!\s*\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*"([^"]+)"\s*\)\s*\)', re.S)
OUT_DIR = re.compile(r'\s*concat!\s*\(\s*env!\s*\(\s*"OUT_DIR"\s*\)', re.S)
CONCAT_PREFIX = re.compile(r'\s*concat!\s*\(\s*"([^"]+)"', re.S)


# The packages scripts/ci/macos-cross.sh and cmux-tui-build-package.yml build
# into the tree (cmux-tui-hook and cmux-tui-host are cmux-tui bins).
PUBLISHED_ROOTS = (
    "acpmux",
    "acpmux-standalone",
    "chatmux-relay",
    "cmux-app-host",
    "cmux-browser-host",
    "cmux-relay",
    "cmux-tui",
    "ghostty-vt-sys",
)

# Tree binaries built from their own Cargo workspaces (macos-cross.sh hosts):
# the cmux-tui crates their lockfiles list are linked too.
OTHER_PUBLISHED_LOCKS = (
    "first-party-apps/cloud/server/Cargo.lock",
    "cmux-tui/bindings/examples/rust-agent-screen-detection/Cargo.lock",
)


def _tracked_cmux_tui_index(root: Path) -> tuple[set[str], set[str], set[str]]:
    """Return (manifests, regular_rs, special_rs) from a single `git ls-files -s -z` call."""
    out = subprocess.run(
        ["git", "-C", str(root), "-c", "core.quotePath=false", "ls-files", "-s", "-z", "--",
         "cmux-tui/*.rs", "cmux-tui/*Cargo.toml"],
        capture_output=True,
        check=True,
        timeout=30,
    ).stdout.decode("utf-8", errors="surrogateescape").split("\0")
    manifests: set[str] = set()
    regular_rs: set[str] = set()
    special_rs: set[str] = set()
    for entry in out:
        if not entry:
            continue
        meta, sep, rel = entry.partition("\t")
        if not sep or not rel:
            continue
        if rel.endswith("Cargo.toml"):
            manifests.add(os.path.dirname(rel))
        elif rel.endswith(".rs"):
            mode = meta.split(" ", 1)[0]
            if mode == "120000":
                special_rs.add(rel)
            elif mode in ("100644", "100755"):
                regular_rs.add(rel)
    return manifests, regular_rs, special_rs


def _tracked_rs_matching(
    root: Path,
    needle: str,
    *,
    _rs_index: tuple[set[str], set[str]] | None = None,
) -> list[str]:
    """Sorted tracked `cmux-tui/*.rs` files containing fixed string `needle`."""
    tui_dir = root / "cmux-tui"
    if _rs_index is not None and shutil.which("rg") is not None and tui_dir.is_dir():
        regular_rs, special_rs = _rs_index
        if not regular_rs and not special_rs:
            return []
        cmd = [
            "rg", "--no-config", "--no-ignore", "--hidden", "--case-sensitive",
            "-a", "-l", "-F", "-0", "-g", "*.rs", "-e", needle, "--", "cmux-tui",
        ]
        try:
            res = subprocess.run(
                cmd,
                cwd=str(root),
                capture_output=True,
                timeout=30,
                env=dict(os.environ, LC_ALL="C"),
            )
        except (OSError, subprocess.TimeoutExpired):
            res = None
        if res is not None and res.returncode in (0, 1):
            hits: set[str] = set()
            for raw_rel in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
                if not raw_rel:
                    continue
                rel = raw_rel[2:] if raw_rel.startswith("./") else raw_rel
                if rel in regular_rs:
                    hits.add(rel)
            needle_b = needle.encode("utf-8")
            for rel in special_rs:
                try:
                    if needle_b in (root / rel).read_bytes():
                        hits.add(rel)
                except OSError:
                    continue
            return sorted(hits)
    res = subprocess.run(
        ["git", "-C", str(root), "-c", "core.quotePath=false", "grep", "-l", "-F", "-z", needle, "--", "cmux-tui/*.rs"],
        capture_output=True,
        check=False,
        timeout=30,
    )
    if res.returncode not in (0, 1):
        return []
    return sorted(p for p in res.stdout.decode("utf-8", errors="surrogateescape").split("\0") if p)


def unpublished_crates(
    root: Path,
    manifests: set[str],
    *,
    _rs_index: tuple[set[str], set[str]] | None = None,
) -> set[str]:
    """Crate directories in the cmux-tui lock that no tree binary links."""
    lock_path = root / "cmux-tui/Cargo.lock"
    try:
        import tomllib
        lock = tomllib.loads(lock_path.read_text(encoding="utf-8"))
    except (OSError, ValueError, ImportError):
        return set()
    graph: dict[str, set[str]] = {}
    for package in lock.get("package", []):
        graph.setdefault(package["name"], set()).update(
            dep.split()[0] for dep in package.get("dependencies", []))
    names: dict[str, str] = {}
    for crate in manifests:
        try:
            name = tomllib.loads((root / crate / "Cargo.toml").read_text(encoding="utf-8"))["package"]["name"]
        except (OSError, ValueError, KeyError, TypeError):
            continue
        if isinstance(name, str):
            names[crate] = name
    tested = _tracked_rs_matching(root, "cmux_next_", _rs_index=_rs_index)
    roots = set(PUBLISHED_ROOTS)
    for other in OTHER_PUBLISHED_LOCKS:
        try:
            roots.update(p["name"] for p in tomllib.loads((root / other).read_text(encoding="utf-8")).get("package", []))
        except (OSError, ValueError, KeyError, TypeError):
            return set()
    for path in tested:
        d = os.path.dirname(path)
        while d and d not in manifests:
            d = os.path.dirname(d)
        if d not in names:
            return set()
        roots.add(names[d])
    if not roots & graph.keys():
        return set()
    closure, stack = set(), [r for r in roots if r in graph]
    while stack:
        name = stack.pop()
        if name not in closure:
            closure.add(name)
            stack.extend(graph.get(name, ()))
    return {crate for crate, name in names.items() if name in graph and name not in closure}


def inputs(root: Path) -> tuple[list[str], set[str]]:
    dirs, blobs = [], set()
    for raw in (root / "scripts/cmux-next/cmux-tui-tree-inputs.txt").read_text().splitlines():
        raw = raw.strip()
        if not raw or raw.startswith("#"):
            continue
        kind, path = raw.split(maxsplit=1)
        (blobs.add(path) if kind == "blob" else dirs.append(path))
    return dirs, blobs


def embeds(root: Path) -> tuple[set[str], list[str]]:
    manifests, regular_rs, special_rs = _tracked_cmux_tui_index(root)
    rs_index = (regular_rs, special_rs)

    def crate_dir(path: str) -> str:
        d = os.path.dirname(path)
        while d and d not in manifests:
            d = os.path.dirname(d)
        return d

    skipped = unpublished_crates(root, manifests, _rs_index=rs_index)
    files = _tracked_rs_matching(root, "include_", _rs_index=rs_index)
    targets, problems = set(), []
    for path in files:
        if not path or os.path.basename(path) == "build.rs":
            continue
        if crate_dir(path) in skipped:
            continue
        text = (root / path).read_text(encoding="utf-8", errors="replace")
        if "include_" not in text:
            continue
        for call in CALL.finditer(text):
            rest = text[call.end():call.end() + 400]
            line = text.count("\n", 0, call.start()) + 1
            if (m := LITERAL.match(rest)):
                target = os.path.normpath(os.path.join(os.path.dirname(path), m.group(1)))
            elif (m := MANIFEST_DIR.match(rest)):
                target = os.path.normpath(os.path.join(crate_dir(path), m.group(1).lstrip("/")))
            elif OUT_DIR.match(rest):
                continue
            elif (m := CONCAT_PREFIX.match(rest)) and "/" in m.group(1):
                target = os.path.normpath(os.path.join(os.path.dirname(path), m.group(1).rsplit("/", 1)[0]))
            else:
                problems.append(f"{path}:{line}: an include_str!/include_bytes! form this check cannot resolve")
                continue
            if target == ".." or target.startswith("../"):
                problems.append(f"{path}:{line}: embeds {target}, outside the repository")
            else:
                targets.add(target)
    return targets, problems


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    root = Path(ap.parse_args().root)
    prism_sock = ""
    prism_digest = None
    prism_meta = None
    prism_cache = None
    try:
        import cmux_tui_tree_inputs_prism_cache as prism_cache  # noqa: PLC0415

        prism_sock = prism_cache.resolve_prism_socket()
        if prism_sock:
            prism_digest, prism_meta = prism_cache.compute_ac_key(
                root=root,
                script_paths=[Path(__file__).resolve()],
            )
            if prism_digest and prism_meta is not None:
                cached = prism_cache.ac_get_verdict(prism_sock, prism_digest, prism_meta)
                if cached is not None:
                    print(f"cmux-tui tree key covers all {cached['target_count']} embedded files")
                    return 0
    except Exception:
        prism_sock = ""
        prism_digest = None
        prism_meta = None

    dirs, blobs = inputs(root)
    targets, problems = embeds(root)
    missing = sorted(t for t in targets
                     if t not in blobs and not any(t == d or t.startswith(d + "/") for d in dirs))
    for p in problems:
        print(f"error: {p}", file=sys.stderr)
    if missing:
        print("error: cmux-tui crates embed files the cmux-tui tree key does not cover. Add these lines to "
              "scripts/cmux-next/cmux-tui-tree-inputs.txt:", file=sys.stderr)
        for t in missing:
            kind = "tree" if (root / t).is_dir() else "blob"
            print(f"{kind} {t}", file=sys.stderr)
    if problems or missing:
        return 1
    if prism_cache is not None and prism_sock and prism_digest and prism_meta is not None:
        try:
            prism_cache.ac_put_verdict(prism_sock, prism_digest, prism_meta, target_count=len(targets))
        except Exception:
            pass
    print(f"cmux-tui tree key covers all {len(targets)} embedded files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
