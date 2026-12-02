#!/usr/bin/env python3
"""The input key of cmux-next-fast-gates.yml's `compile (changed cmux-tui crates)`: what its compile reads, as one hash.

The job reuses a green compile of the same merged tree or selected inputs. Both keys include the
base-to-merge change, resolved Clippy invocation, and effective Rust toolchain. The base determines which
targets get checked and which lint spans belong to the PR.

The selected-input key covers the packages `.github/scripts/cmux-tui-clippy-changed.py`
selects (`--selected-out`: the changed workspace members and every member that depends on one), and what a
`cargo clippy --all-targets -p` of those reads is each selected crate's directory, the crates it reaches by path
dependency and the files its sources name (scripts/ci/cargo_test_verdict.py tested_crate_inputs, the reader
affected_jobs.py routes by), the workspace files (affected-jobs.json `workspace_inputs`: manifest, lock, toolchain,
cargo and clippy config), every submodule's commit, cargo-hakari's workspace-hack member (named beside the selection over a seeded target),
and the job's own scripts and workflow. The key hashes the sorted package names and the object ID of each of
those paths at HEAD. A base commit that touches none of those paths and leaves the PR's change intact keeps the key.

Anything unread (no names, an unknown package, an unreadable manifest or blob) prints no key, and no key is no reuse.
Only a pull request run reuses (.github/actions/tree-result): a push to the base, and so every nightly input, compiles.

    compile_rust_inputs_key.py (--names FILE | --merged-tree) --base SHA --scope HASH --toolchain HASH [--repo ROOT] [--rev HEAD]

Tests: tests/test_ci_compile_rust_inputs_key.py.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import cargo_test_verdict  # noqa: E402
import git_tree  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WORKSPACE = "cmux-tui"
KEY_VERSION = "compile-rust-inputs-3"
# cargo-hakari's member: the compile names it beside the selection when the target holds the base seed
# (cmux-tui-clippy-changed.py seeded_scope), so its manifest is always an input.
HACK = "cmux-workspace-hack"
# The job's own files: a change to how it compiles or judges is a change to its result.
JOB_FILES = (
    ".cargo/",
    ".github/workflows/cmux-next-fast-gates.yml",
    ".github/scripts/cmux-tui-clippy-changed.py",
    ".github/scripts/cmux-tui-fmt-changed.py",
    "scripts/cmux-next/rust_panic_ratchet.py",
    "scripts/ci/compile_rust_inputs_key.py",
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/affected-jobs.json",
    "scripts/ci/git_tree.py",
    "scripts/ci/warnings_policy.py",
    "scripts/ci/clippy-base-seed.sh",
    ".github/actions/setup-cmux-tui-rust/",
    ".github/actions/tree-result/",
    "scripts/ci/apt-ensure.sh",
    "scripts/ci/init-submodule.sh",
    "scripts/ghostty-zig-version.sh",
    "scripts/install-zig-ci.sh",
    "scripts/ci/tree_result.py",
)


def package_dirs(tree: git_tree.GitTree) -> dict[str, str]:
    """{package name: its directory} of every Cargo.toml with a [package] under the workspace at TREE."""
    found: dict[str, str] = {}
    for path in tree.files(WORKSPACE, "Cargo.toml"):
        if posixpath.basename(path) != "Cargo.toml":
            continue
        name = tomllib.loads(tree.text(path)).get("package", {}).get("name")
        if isinstance(name, str):
            found.setdefault(name, posixpath.dirname(path))
    return found


def inputs(tree: git_tree.GitTree, names: list[str], workspace_inputs: list[str]) -> list[str]:
    """Every path the compile of NAMES reads at TREE. Raises KeyError for a name no package has."""
    dirs = package_dirs(tree)
    found = set(workspace_inputs) | set(JOB_FILES)
    # Every submodule's commit: a build script that reads one (ghostty-vt-sys, ghostty-next) reads files the tree
    # lists only as the gitlink, so a bump of any submodule is a new key.
    found |= {path for path, (mode, _oid) in tree.entries().items() if mode == git_tree.SUBMODULE}
    for name in [*names, *([HACK] if HACK in dirs and HACK not in names else [])]:
        found |= set(cargo_test_verdict.tested_crate_inputs(tree, dirs[name]))
    return sorted(found)


def git_bytes(repo: Path, *args: str) -> bytes:
    return subprocess.check_output(["git", "-C", str(repo), *args], timeout=git_tree.GIT_SECONDS)


def change_id(repo: Path, base: str, rev: str) -> str:
    # The raw diff carries paths, modes, and both blobs. This identifies the changed lines without reading
    # patch bodies or hashing unrelated paths from the base tree.
    changed = git_bytes(repo, "diff-tree", "--no-commit-id", "-r", "--raw", "-z", "--no-renames", "--no-abbrev",
                        "--no-relative", "--ignore-submodules=none", base, rev, "--")
    return hashlib.sha256(changed).hexdigest()


def key(tree: git_tree.GitTree, names: list[str], workspace_inputs: list[str], comparison: str) -> str:
    entries = tree.entries()
    names = sorted(set(names))
    digest = hashlib.sha256(f"{KEY_VERSION}\0{comparison}\0{','.join(names)}\0".encode())
    for entry in inputs(tree, names, workspace_inputs):
        path = entry.rstrip("/")
        found = entries.get(path)
        if found is not None and found[0] == git_tree.SYMLINK:
            found = tree.resolve(path)
            found = found[1:] if found is not None else None
        digest.update(f"{path}\0{found[0] + ' ' + found[1] if found else 'absent'}\n".encode())
    return digest.hexdigest()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    scope = parser.add_mutually_exclusive_group(required=True)
    scope.add_argument("--names", type=Path, help="cmux-tui-clippy-changed.py --selected-out's file")
    scope.add_argument("--merged-tree", action="store_true", help="key the whole merge tree")
    parser.add_argument("--base", required=True, help="the base used to select targets and attribute lints")
    parser.add_argument("--scope", required=True, help="the resolved Clippy command reported by the selector")
    parser.add_argument("--toolchain", required=True, help="hash of the effective Rust toolchain")
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--rev", default="HEAD")
    args = parser.parse_args(argv)
    try:
        if not all(re.fullmatch(r"[0-9a-f]{64}", value) for value in (args.scope, args.toolchain)):
            raise ValueError("no resolved Clippy scope or toolchain")
        change = change_id(args.repo, args.base, args.rev)
        comparison = f"{change}-{args.scope}-{args.toolchain}"
        if args.merged_tree:
            tree_id = git_bytes(args.repo, "rev-parse", "--verify", f"{args.rev}^{{tree}}").decode().strip()
            value = hashlib.sha256(f"{KEY_VERSION}-{tree_id}-{comparison}".encode()).hexdigest()
        else:
            names = [n.strip() for n in args.names.read_text(encoding="utf-8").splitlines() if n.strip()]
            workspace_inputs = json.loads((args.repo / "scripts/ci/affected-jobs.json").read_text(encoding="utf-8"))[
                "workspace_inputs"]
            if not names:
                raise ValueError("no selected packages")
            with git_tree.GitTree(args.repo, args.rev) as tree:
                value = key(tree, names, workspace_inputs, comparison)
    except (OSError, ValueError, KeyError, git_tree.Unreadable, subprocess.SubprocessError) as why:
        print(f"compile_rust_inputs_key: no key ({type(why).__name__}: {why}); the job compiles", file=sys.stderr)
        return 0
    print(f"compile key {value}")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
            out.write(f"key={value}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
