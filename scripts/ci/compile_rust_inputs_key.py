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
and the job's own scripts and workflow. The job's own files are the step's declared inputs in the step table
(ci/steps.d/compile-rust-changed.toml); the rest are added here per change. The key is the one result key
(scripts/ci/result_key.py, cmuxterm-hq RFD 0217 part 2) over the sorted package names and the object id of each of
those paths at HEAD. Two merged trees with the same key give the compile the same files, so a
green result of one is the result of the other; a base commit that touches any of them changes the key and the job
compiles.

Anything unread (no names, an unknown package, an unreadable manifest or blob, a step table that does not load) prints
no key, and no key is no reuse.
Only a pull request run reuses (.github/actions/tree-result): a push to the base, and so every nightly input, compiles.

    compile_rust_inputs_key.py --names FILE [--repo ROOT] [--rev HEAD]

Tests: tests/test_ci_compile_rust_inputs_key.py.
"""
from __future__ import annotations

import argparse
import json
import os
import posixpath
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import cargo_test_verdict  # noqa: E402
import ci_steps  # noqa: E402
import git_tree  # noqa: E402
import result_key  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WORKSPACE = "cmux-tui"
# The step's name in the step table, where its own files are declared (`inputs`).
STEP = "compile-rust-changed"
KEY_VERSION = "compile-rust-inputs-2"
# cargo-hakari's member: the compile names it beside the selection when the target holds the base seed
# (cmux-tui-clippy-changed.py seeded_scope), so its manifest is always an input.
HACK = "cmux-workspace-hack"


# The job's own files before the step table declared them (cmux ci/steps.d/compile-rust-changed.toml). cmux's jobs run
# these scripts from cmux-infra's ci-stable ref, which can land before cmux's table carries the step: a table that loads
# but has no such step keys over this list, so the compile key never goes blank on the base meanwhile.
JOB_FILES = (
    ".github/workflows/cmux-next-fast-gates.yml",
    ".github/scripts/cmux-tui-clippy-changed.py",
    ".github/scripts/cmux-tui-fmt-changed.py",
    "scripts/cmux-next/rust_panic_ratchet.py",
    "scripts/ci/compile_rust_inputs_key.py",
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/affected-jobs.json",
    ".github/actions/tree-result/",
    "scripts/ci/tree_result.py",
    "scripts/ci/result_key.py",
)


def job_files(table: Path = ci_steps.TABLE) -> list[str]:
    """The job's own files: the step's declared inputs (a change to how it compiles or judges is a change to its
    result), or JOB_FILES while the table declares no such step. Raises ci_steps.TableError (a ValueError) when the
    table does not load, and ValueError when the step is declared without the workflow that runs it."""
    step = ci_steps.load(table).steps.get(STEP)
    if step is None:
        return result_key.literal_paths(JOB_FILES)
    if not step.workflow:
        raise ValueError(f"the step table declares {STEP} without the workflow that runs it")
    return result_key.literal_paths(step.inputs)


def package_dirs(tree: git_tree.GitTree) -> dict[str, str]:
    """{package name: its directory} of every Cargo.toml with a [package] under the workspace at TREE."""
    manifests = [
        path for path in tree.files(WORKSPACE, "Cargo.toml") if posixpath.basename(path) == "Cargo.toml"
    ]
    index = cargo_test_verdict._index(tree)
    index.prefetch_blobs(manifests)
    found: dict[str, str] = {}
    for path in manifests:
        crate_dir = posixpath.dirname(path)
        manifest = index.manifest(crate_dir, wrap_toml_error=False)
        if not manifest:
            continue
        name = manifest.get("package", {}).get("name")
        if isinstance(name, str):
            found.setdefault(name, crate_dir)
    return found


def inputs(tree: git_tree.GitTree, names: list[str], workspace_inputs: list[str],
           declared: list[str] | None = None) -> list[str]:
    """Every path the compile of NAMES reads at TREE: the step's DECLARED inputs (job_files) and what this change
    selects. Raises KeyError for a name no package has."""
    dirs = package_dirs(tree)
    found = set(workspace_inputs) | set(job_files() if declared is None else declared)
    # Every submodule's commit: a build script that reads one (ghostty-vt-sys, ghostty-next) reads files the tree
    # lists only as the gitlink, so a bump of any submodule is a new key.
    found |= {path for path, (mode, _oid) in tree.entries().items() if mode == git_tree.SUBMODULE}
    ordered = list(dict.fromkeys([*names, *([HACK] if HACK in dirs and HACK not in names else [])]))
    for name in ordered:
        found |= set(cargo_test_verdict.tested_crate_inputs(tree, dirs[name]))
    return sorted(found)


def key(tree: git_tree.GitTree, names: list[str], workspace_inputs: list[str],
        declared: list[str] | None = None) -> str:
    """The one result key (result_key.result_key) of the step over what the compile of NAMES reads at TREE."""
    names = sorted(set(names))
    files = result_key.tree_files(tree, inputs(tree, names, workspace_inputs, declared))
    return result_key.result_key(STEP, files, version=KEY_VERSION, extra={"packages": names})


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--names", type=Path, required=True, help="cmux-tui-clippy-changed.py --selected-out's file")
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--rev", default="HEAD")
    args = parser.parse_args(argv)
    try:
        names = [n.strip() for n in args.names.read_text(encoding="utf-8").splitlines() if n.strip()]
        workspace_inputs = json.loads((args.repo / "scripts/ci/affected-jobs.json").read_text(encoding="utf-8"))[
            "workspace_inputs"]
        if not names:
            raise ValueError("no selected packages")
        with git_tree.GitTree(args.repo, args.rev) as tree:
            value = key(tree, names, workspace_inputs)
    except (OSError, ValueError, KeyError, git_tree.Unreadable) as why:  # TOMLDecodeError, TableError: ValueError
        print(f"compile_rust_inputs_key: no key ({type(why).__name__}: {why}); the job compiles", file=sys.stderr)
        return 0
    print(f"{len(names)} selected packages; key {value}")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
            out.write(f"key={value}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
