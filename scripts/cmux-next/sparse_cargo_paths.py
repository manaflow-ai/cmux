#!/usr/bin/env python3
"""The folders of every package cargo loads for the cmux-tui workspace, for a sparse checkout.

usage: sparse_cargo_paths.py           print them, repo-relative, one per line
       sparse_cargo_paths.py --add     add them to this sparse checkout until none is missing (no-op when not sparse)

cargo loads every workspace member and every path dependency, path [patch] and `workspace.dependencies` path before it
builds even one package, and a member whose folder is missing fails the whole command. cmux-tui's manifests point
outside cmux-tui/ (workers/cmux-vm/cli, first-party-apps/cloud/server), so a hand-written sparse list breaks the day a
manifest adds such a path. A job whose cargo build runs inside a script (build-web-bundles.sh runs
gen-github-refs-wasm.mjs) calls --add after its checkout instead of listing folders; tests/test_ci_sparse_cargo_path_deps.py
uses the same closure.
"""
from __future__ import annotations

import glob
import os
from pathlib import Path
import subprocess
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[2]
WORKSPACE = "cmux-tui/Cargo.toml"


def path_sources(manifest: dict) -> list[str]:
    """Every `path = ...` a manifest's dependency tables and [patch] name."""
    tables: list[dict] = []

    def deps(t: dict) -> None:
        for key in ("dependencies", "dev-dependencies", "build-dependencies"):
            tables.append(t.get(key) or {})
        for target in (t.get("target") or {}).values():
            deps(target)

    deps(manifest)
    tables.append((manifest.get("workspace") or {}).get("dependencies") or {})
    tables.extend((manifest.get("patch") or {}).values())
    return [spec["path"] for table in tables for spec in table.values() if isinstance(spec, dict) and "path" in spec]


def workspace_packages(root: Path = ROOT) -> tuple[list[str], list[str]]:
    """(the package folders the closure reaches, the ones whose Cargo.toml this worktree lacks), repo-relative."""
    ws_manifest = root / WORKSPACE
    if not ws_manifest.is_file():
        return ["cmux-tui"], ["cmux-tui"]
    ws = tomllib.loads(ws_manifest.read_text()).get("workspace") or {}
    excluded = {os.path.normpath(os.path.join("cmux-tui", e)) for e in ws.get("exclude") or []}
    todo = []
    for member in ws.get("members") or []:
        for hit in sorted(glob.glob(str(root / "cmux-tui" / member / "Cargo.toml"))):
            rel = os.path.relpath(os.path.dirname(hit), root)
            if rel not in excluded:
                todo.append(rel)
    todo += [os.path.normpath(os.path.join("cmux-tui", p)) for p in path_sources(tomllib.loads(ws_manifest.read_text()))]
    seen: set[str] = set()
    missing: list[str] = []
    while todo:
        pkg = todo.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        manifest = root / pkg / "Cargo.toml"
        if not manifest.is_file():
            missing.append(pkg)
            continue
        todo += [os.path.normpath(os.path.join(pkg, p)) for p in path_sources(tomllib.loads(manifest.read_text()))]
    return sorted(seen | {"cmux-tui"}), sorted(missing)


def sparse(root: Path) -> bool:
    out = subprocess.run(["git", "-C", str(root), "config", "--bool", "core.sparseCheckout"], capture_output=True,
                         text=True).stdout.strip()
    return out == "true"


def add(root: Path) -> int:
    """Add the closure to the sparse checkout; each pass can reveal manifests a newly added folder names."""
    if not sparse(root):
        print("sparse_cargo_paths: not a sparse checkout; nothing to add")
        return 0
    adding = ["cmux-tui"]
    for n in range(1, 9):
        subprocess.run(["git", "-C", str(root), "sparse-checkout", "add", "--stdin"], check=True, text=True,
                       input="".join(f"/{p}/\n" for p in adding))
        packages, missing = workspace_packages(root)
        print(f"sparse_cargo_paths: pass {n}: {len(packages)} packages, {len(missing)} still outside the checkout")
        if not missing:
            return 0
        adding = missing
    print(f"::error::sparse_cargo_paths: still missing {', '.join(missing)}")
    return 1


def main(argv: list[str]) -> int:
    if argv == ["--add"]:
        return add(Path.cwd())
    if argv:
        print(__doc__, file=sys.stderr)
        return 2
    for pkg in workspace_packages(Path.cwd())[0]:
        print(pkg)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
