#!/usr/bin/env python3
"""The input key of ios-link-ffi-linux.yml's jobs: everything their build and tests read, as one hash.

`iOS link FFI on Linux` (the Swift to Rust FFI linkage tests, and the iPhone link against the NIGHTLY Mac host) had no
result reuse: every base merge of a pull request that routes it ran both jobs again, 7-11 min each plus the queue
(#70609, 2026-12-01: queued 27.7 min, then 11.1 min, on a head whose own diff had not changed). This key lets a pull
request reuse a green result of the same inputs (.github/actions/tree-result), the way compile (changed cmux-tui crates)
does. What the jobs read, at HEAD:

- cmux-next-ios/rust/, all of it (the FFI and host crates, their workspace manifest, lock and toolchain, the scripts);
- every cmux-tui crate a manifest there names by `path = ...`, with what that crate reads
  (scripts/ci/cargo_test_verdict.py tested_crate_inputs: its directory, the crates it reaches by path, the files its
  sources name), and the cmux-tui workspace files those crates inherit from;
- cmux-next-ios/CmuxMobileKit/, all of it (`swift test --package-path` builds the package), and every local Swift
  package its Package.swift names by `.package(path:)`, followed transitively;
- every submodule's commit, the job's workflow and the scripts and actions its steps run;
- with --extra (the pair-skew job: the NIGHTLY sourceCommit it dials), that value.

Anything unread prints no key, and no key is no reuse. Only a pull request run reuses; a push to feat-cmux-next runs
both jobs in full.

    ios_link_ffi_inputs_key.py --job JOB [--extra TEXT] [--repo ROOT] [--rev HEAD]

Tests: tests/test_ci_ios_link_ffi_inputs_key.py.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import posixpath
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import cargo_test_verdict  # noqa: E402
import git_tree  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
KEY_VERSION = "ios-link-ffi-inputs-1"
RUST = "cmux-next-ios/rust"
KIT = "cmux-next-ios/CmuxMobileKit"
WORKSPACE_FILES = ("cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml",
                   "cmux-tui/rust-toolchain", "cmux-tui/.cargo/")
JOB_FILES = (
    ".github/workflows/ios-link-ffi-linux.yml",
    "scripts/ci/apt-retry.sh",
    "scripts/ci/mobile-pair-skew.sh",
    "scripts/ci/ios_link_ffi_inputs_key.py",
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/git_tree.py",
    "scripts/ci/tree_result.py",
    ".github/actions/tree-result/",
)
CARGO_PATH = re.compile(r'\bpath\s*=\s*"([^"]+)"')
SWIFT_PATH = re.compile(r'\.package\s*\(\s*path\s*:\s*"([^"]+)"')


def under(path: str, directory: str) -> bool:
    return path == directory or path.startswith(directory + "/")


def cmux_tui_crates(tree: git_tree.GitTree) -> list[str]:
    """The cmux-tui crate directories the cmux-next-ios/rust manifests name by path."""
    found = set()
    for manifest in tree.files(RUST, "Cargo.toml"):
        if posixpath.basename(manifest) != "Cargo.toml":
            continue
        here = posixpath.dirname(manifest)
        for rel in CARGO_PATH.findall(tree.text(manifest)):
            at = posixpath.normpath(posixpath.join(here, rel))
            if under(at, "cmux-tui") and tree.is_file(f"{at}/Cargo.toml"):
                found.add(at)
    return sorted(found)


def swift_packages(tree: git_tree.GitTree, start: str = KIT) -> list[str]:
    """START and every local Swift package its Package.swift names by .package(path:), transitively."""
    seen, queue = set(), [start]
    while queue:
        package = queue.pop()
        if package in seen or package.startswith("..") or not tree.is_file(f"{package}/Package.swift"):
            continue
        seen.add(package)
        for rel in SWIFT_PATH.findall(tree.text(f"{package}/Package.swift")):
            queue.append(posixpath.normpath(posixpath.join(package, rel)))
    if start not in seen:
        raise ValueError(f"{start}/Package.swift is missing")
    return sorted(seen)


def inputs(tree: git_tree.GitTree) -> list[str]:
    found = {RUST, *WORKSPACE_FILES, *JOB_FILES, *swift_packages(tree)}
    found |= {path for path, (mode, _oid) in tree.entries().items() if mode == git_tree.SUBMODULE}
    for crate in cmux_tui_crates(tree):
        found |= set(cargo_test_verdict.tested_crate_inputs(tree, crate))
    return sorted(found)


def key(tree: git_tree.GitTree, job: str, extra: str = "") -> str:
    entries = tree.entries()
    digest = hashlib.sha256(f"{KEY_VERSION}\0{job}\0{extra}\0".encode())
    for entry in inputs(tree):
        path = entry.rstrip("/")
        found = entries.get(path)
        if found is not None and found[0] == git_tree.SYMLINK:
            found = tree.resolve(path)
            found = found[1:] if found is not None else None
        digest.update(f"{path}\0{found[0] + ' ' + found[1] if found else 'absent'}\n".encode())
    return digest.hexdigest()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--job", required=True)
    parser.add_argument("--extra", default="")
    parser.add_argument("--repo", type=Path, default=ROOT)
    parser.add_argument("--rev", default="HEAD")
    args = parser.parse_args(argv)
    try:
        with git_tree.GitTree(args.repo, args.rev) as tree:
            value = key(tree, args.job, args.extra)
    except (OSError, ValueError, KeyError, git_tree.Unreadable) as why:
        print(f"ios_link_ffi_inputs_key: no key ({type(why).__name__}: {why}); the job runs", file=sys.stderr)
        return 0
    print(f"{args.job}: key {value}")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
            out.write(f"key={value}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
