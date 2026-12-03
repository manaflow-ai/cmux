#!/usr/bin/env python3
"""The input key of cmux-next-fast-gates.yml's `compile (changed cmux-tui crates)`: what its compile reads, as one hash.

The job already reuses a green compile of the same merged tree (`git rev-parse HEAD^{tree}`). That key changes with
every commit of the base: a base merge, or a land-tier label event whose merge commit took a newer base, compiled the
same crates from the same files again, 19-26 min each. #70609's base-merge head and #70747's ready-to-land run
(2026-12-01, a second 21 min compile of an unchanged head) were the slowest checks of their heads.

This key is narrower and still exact: the job compiles the packages `.github/scripts/cmux-tui-clippy-changed.py`
selects (`--selected-out`: the changed workspace members and every member that depends on one), and what a
`cargo clippy --all-targets -p` of those reads is each selected crate's directory, the crates it reaches by path
dependency and the files its sources name (scripts/ci/cargo_test_verdict.py tested_crate_inputs, the reader
affected_jobs.py routes by), the workspace files (affected-jobs.json `workspace_inputs`: manifest, lock, toolchain,
cargo and clippy config), every submodule's commit, cargo-hakari's workspace-hack member (named beside the selection over a seeded target),
and the job's own scripts and workflow. Both keys also hash the base-to-merge delta in cmux-tui/ and whether the
restored workspace seed changes Cargo's scope. The delta decides which targets and changed lines the job checks,
even when the resulting source is identical.

An unread comparison or input prints no key. Only a pull request reuses (.github/actions/tree-result).

    compile_rust_inputs_key.py --base REV (--whole-tree | --names FILE) [--seed-dir DIR] [--repo ROOT] [--rev HEAD]

Tests: tests/test_ci_compile_rust_inputs_key.py.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import sys
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import cargo_test_verdict  # noqa: E402
import git_tree  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WORKSPACE = "cmux-tui"
KEY_VERSION = "compile-rust-verdict-3"
SEED_MARKER = ".cmux-clippy-workspace-seed"
# cargo-hakari's member: the compile names it beside the selection when the target holds the base seed
# (cmux-tui-clippy-changed.py seeded_scope), so its manifest is always an input.
HACK = "cmux-workspace-hack"
# The job's own files: a change to how it compiles or judges is a change to its result.
JOB_FILES = (
    ".gitattributes",
    ".cargo/",
    ".github/workflows/cmux-next-fast-gates.yml",
    ".github/actions/setup-cmux-tui-rust/",
    ".github/scripts/cmux-tui-clippy-changed.py",
    ".github/scripts/cmux-tui-fmt-changed.py",
    "scripts/install-zig-ci.sh",
    "scripts/cmux-next/rust_panic_ratchet.py",
    "scripts/ci/compile_rust_inputs_key.py",
    "scripts/ci/clippy-base-seed.sh",
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/affected-jobs.json",
    ".github/actions/tree-result/",
    "scripts/ci/tree_result.py",
    "scripts/ci/git_tree.py",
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


def inputs(tree: git_tree.GitTree, names: list[str], workspace_inputs: list[str], seeded: bool) -> list[str]:
    """Every path the compile of NAMES reads at TREE."""
    dirs = package_dirs(tree)
    if seeded and HACK not in dirs:
        raise ValueError("the workspace seed expands the compile beyond the selected packages")
    found = set(workspace_inputs) | set(JOB_FILES)
    # Every submodule's commit: a build script that reads one (ghostty-vt-sys, ghostty-next) reads files the tree
    # lists only as the gitlink, so a bump of any submodule is a new key.
    found |= {path for path, (mode, _oid) in tree.entries().items() if mode == git_tree.SUBMODULE}
    for name in [*names, *([HACK] if HACK in dirs and HACK not in names else [])]:
        found |= set(cargo_test_verdict.tested_crate_inputs(tree, dirs[name]))
    return sorted(found)


def comparison(tree: git_tree.GitTree, base: str) -> bytes:
    """Paths, modes and old/new object IDs determining the workspace diff, without reading the blobs."""
    return tree.git("diff", "--raw", "-z", "--no-abbrev", "--no-renames", base, tree.ref, "--", WORKSPACE)


def whole_tree_key(tree: git_tree.GitTree, base: str, *, seeded: bool = False) -> str:
    digest = hashlib.sha256(f"{KEY_VERSION}\0tree\0{seeded}\0".encode())
    digest.update(tree.git("rev-parse", f"{tree.ref}^{{tree}}"))
    digest.update(comparison(tree, base))
    return digest.hexdigest()


def key(tree: git_tree.GitTree, base: str, names: list[str], workspace_inputs: list[str], *, seeded: bool = False) -> str:
    entries = tree.entries()
    names = sorted(set(names))
    digest = hashlib.sha256(f"{KEY_VERSION}\0inputs\0{seeded}\0{','.join(names)}\0".encode())
    for entry in inputs(tree, names, workspace_inputs, seeded):
        path = entry.rstrip("/")
        found = entries.get(path)
        if found is not None and found[0] == git_tree.SYMLINK:
            found = tree.resolve(path)
            found = found[1:] if found is not None else None
        digest.update(f"{path}\0{found[0] + ' ' + found[1] if found else 'absent'}\n".encode())
    digest.update(comparison(tree, base))
    return digest.hexdigest()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True, help="the same comparison commit passed to clippy --base")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--whole-tree", action="store_true")
    mode.add_argument("--names", type=Path, help="cmux-tui-clippy-changed.py --selected-out's file")
    parser.add_argument("--seed-dir", default="", help="the target directory restored by the Clippy seed step")
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--rev", default="HEAD")
    args = parser.parse_args(argv)
    try:
        target = args.seed_dir or os.environ.get("CARGO_TARGET_DIR")
        seeded = bool(target and (Path(target) / SEED_MARKER).is_file())
        with git_tree.GitTree(args.repo, args.rev) as tree:
            if args.whole_tree:
                value = whole_tree_key(tree, args.base, seeded=seeded)
            else:
                names = args.names.read_text(encoding="utf-8").split()
                if not names:
                    raise ValueError("no selected packages")
                workspace_inputs = json.loads(
                    (args.repo / "scripts/ci/affected-jobs.json").read_text(encoding="utf-8"))["workspace_inputs"]
                value = key(tree, args.base, names, workspace_inputs, seeded=seeded)
    except (OSError, ValueError, KeyError, git_tree.Unreadable) as why:  # TOMLDecodeError is a ValueError
        print(f"compile_rust_inputs_key: no key ({type(why).__name__}: {why}); the job compiles", file=sys.stderr)
        return 0
    print(f"compile-rust verdict key: {value}")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
            out.write(f"key={value}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
