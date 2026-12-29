#!/usr/bin/env python3
"""cargo_target_strip.py TARGET_DIR (--cargo-metadata FILE | --workspace-crates NAME...) [--keep NAME...] : keep only third-party build output.

The fast tier's cargo target dir goes to R2 (scripts/ci/r2-cache.sh) so a runner outside Blacksmith restores
compiled dependencies instead of rebuilding about 495 crates. What a later commit rebuilds anyway is dropped
first, as Swatinem/rust-cache's cleanup does: the workspace's own crates (their deps/, .fingerprint/ and build/
entries), incremental state, and the top-level binaries of each profile dir. A dependency's artifacts stay.

Workspace names come from `cargo metadata --no-deps` (the workflow passes its JSON, or the names, so this script
needs no cargo).
--workspace-crates are package and library names: every entry of theirs goes. --workspace-binaries are the
test, bench, bin and example target names: only their executables in deps/ go. Such a name may equal a
third-party crate's (cmux-tailnet-local's tests/http.rs is `http`, acpmux-team-space's tests/digest.rs is
`digest`), and matching it on every entry deleted the third-party http and digest, so a restore rebuilt them
and their 24 dependents. --keep names workspace packages whose output stays: ghostty-vt-sys, whose build
script's zig build of libghostty-vt took 24 minutes of a 30-minute job. The workflow records source mtimes
next to it (scripts/blacksmith-testbox-source-mtimes.py) so cargo reuses it on an unchanged ghostty-next.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import shutil
import stat
import sys
from pathlib import Path


def normalized(names: list[str]) -> set[str]:
    out: set[str] = set()
    for name in names:
        out.add(name.replace("-", "_"))
    return out


def stem(entry: str) -> str:
    """`libcmux_json-0a1b2c.rlib` -> `cmux_json`; `cmux-json-0a1b2c` -> `cmux_json`."""
    # Only a library file carries rustc's `lib` prefix; a fingerprint or build dir (`libc-99bb`) does not.
    is_library = entry.rsplit(".", 1)[-1] in {"rlib", "rmeta", "so", "a"} and "." in entry
    name = entry[3:] if is_library and entry.startswith("lib") else entry
    head = name.split(".", 1)[0]
    if "-" in head:
        head = head.rsplit("-", 1)[0]
    return head.replace("-", "_")


_PROFILE_LEAF_DIRS = frozenset({".fingerprint", "deps", "build", "incremental", "examples"})


def profile_dirs(target: Path) -> list[Path]:
    """target/<profile>, target/<triple>/<profile> and target/groups/<n>/<triple>/<profile>: every directory with a .fingerprint child."""
    found: set[Path] = set()
    # Bounded os.scandir BFS (depth 0..4, matching */*/*/*/.fingerprint) that prunes Cargo's
    # leaf artifact subtrees instead of globbing through tens of thousands of build/incremental dirs.
    stack: list[tuple[str, int]] = [(os.fspath(target), 0)]
    while stack:
        current, depth = stack.pop()
        try:
            with os.scandir(current) as entries:
                subdirs: list[str] = []
                has_fp = False
                for entry in entries:
                    name = entry.name
                    if name == ".fingerprint":
                        has_fp = True
                        continue
                    if depth < 4 and name not in _PROFILE_LEAF_DIRS:
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                subdirs.append(entry.path)
                        except OSError:
                            pass
                if has_fp:
                    found.add(Path(current))
                for sub in subdirs:
                    stack.append((sub, depth + 1))
        except OSError:
            pass
    return sorted(found)


def _dir_size_bytes(root: str) -> int:
    total = 0
    stack = [root]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as entries:
                for entry in entries:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.is_file(follow_symlinks=False):
                            total += entry.stat(follow_symlinks=False).st_size
                        elif entry.is_symlink() and entry.is_file(follow_symlinks=True):
                            total += entry.stat(follow_symlinks=True).st_size
                    except OSError:
                        pass
        except OSError:
            pass
    return total


def _rmtree_and_size(root: str) -> int:
    """Single-pass post-order walk: sum bytes and unlink/rmdir without double-walking the tree."""
    total = 0
    # Iterative post-order traversal: (path, visited_children).
    stack: list[tuple[str, bool]] = [(root, False)]
    while stack:
        current, visited = stack.pop()
        if visited:
            try:
                os.rmdir(current)
            except OSError:
                pass
            continue
        stack.append((current, True))
        try:
            with os.scandir(current) as entries:
                for entry in entries:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, False))
                        elif entry.is_file(follow_symlinks=False):
                            total += entry.stat(follow_symlinks=False).st_size
                            os.unlink(entry.path)
                        elif entry.is_symlink():
                            try:
                                if entry.is_file(follow_symlinks=True):
                                    total += entry.stat(follow_symlinks=True).st_size
                            except OSError:
                                pass
                            os.unlink(entry.path)
                        else:
                            os.unlink(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass
    return total


def remove(path: Path) -> int:
    path_str = os.fspath(path)
    try:
        st = os.lstat(path_str)
    except OSError:
        return 0
    if stat.S_ISLNK(st.st_mode):
        try:
            target_st = os.stat(path_str)
            size = _dir_size_bytes(path_str) if stat.S_ISDIR(target_st.st_mode) else target_st.st_size
        except OSError:
            size = 0
        try:
            os.unlink(path_str)
        except OSError:
            pass
        return size
    if stat.S_ISDIR(st.st_mode):
        return _rmtree_and_size(path_str)
    size = st.st_size
    try:
        os.unlink(path_str)
    except OSError:
        pass
    return size


BINARY_KINDS = {"test", "bench", "bin", "example"}


def metadata_names(path: Path) -> tuple[list[str], list[str]]:
    """(package and library target names, test/bench/bin/example target names) from `cargo metadata --no-deps`."""
    packages = json.loads(path.read_text(encoding="utf-8"))["packages"]
    crates = {p["name"] for p in packages}
    binaries: set[str] = set()
    for package in packages:
        for target in package["targets"]:
            (binaries if BINARY_KINDS & set(target["kind"]) else crates).add(target["name"])
    return sorted(crates), sorted(binaries)


def is_executable(entry: Path) -> bool:
    """A test, bench or bin target's binary: `http-0a1b2c`, no extension (a library's files all have one)."""
    return entry.is_file() and not entry.is_symlink() and "." not in entry.name


def strip(target: Path, crates: set[str], binaries: set[str] | None = None, keep: set[str] | None = None) -> tuple[int, int]:
    crates = crates - (keep or set())
    binaries = (binaries or set()) - crates - (keep or set())
    to_remove: list[Path] = []
    for profile in profile_dirs(target):
        try:
            with os.scandir(profile) as entries:
                profile_entries = list(entries)
        except OSError:
            continue
        for entry in profile_entries:
            is_link = entry.is_symlink()
            if is_link or entry.is_file(follow_symlinks=False):
                # Top-level outputs (binaries, .d files, rlibs a later build relinks) are workspace products.
                to_remove.append(Path(entry.path))
            elif entry.name in {"incremental", "examples"}:
                to_remove.append(Path(entry.path))
        for sub in (".fingerprint", "build", "deps"):
            folder = profile / sub
            try:
                with os.scandir(folder) as entries:
                    folder_entries = list(entries)
            except OSError:
                continue
            for entry in folder_entries:
                name = stem(entry.name)
                if name in crates or (
                    sub == "deps"
                    and name in binaries
                    and "." not in entry.name
                    and not entry.is_symlink()
                    and entry.is_file(follow_symlinks=False)
                ):
                    to_remove.append(Path(entry.path))
    removed = len(to_remove)
    if removed >= 16:
        workers = min(8, os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            freed = sum(pool.map(remove, to_remove))
    else:
        freed = sum(remove(p) for p in to_remove)
    return removed, freed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("target", type=Path)
    names = parser.add_mutually_exclusive_group(required=True)
    names.add_argument("--cargo-metadata", type=Path)
    names.add_argument("--workspace-crates", nargs="+")
    parser.add_argument("--workspace-binaries", nargs="*", default=[])
    parser.add_argument("--keep", nargs="*", default=[])
    args = parser.parse_args(argv)
    if not args.target.is_dir():
        print(f"cargo_target_strip: {args.target} is not a directory; nothing to strip")
        return 0
    crates, binaries = args.workspace_crates, args.workspace_binaries
    if args.cargo_metadata is not None:
        crates, more = metadata_names(args.cargo_metadata)
        binaries = binaries + more
    removed, freed = strip(args.target, normalized(crates), normalized(binaries), normalized(args.keep))
    print(f"cargo_target_strip: removed {removed} workspace entries, {freed / 2**20:.0f} MiB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
