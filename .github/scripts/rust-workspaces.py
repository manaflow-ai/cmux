#!/usr/bin/env python3
"""Pull-request clippy and tests for every Cargo workspace outside the cmux-tui one.

Usage:
  rust-workspaces.py check [--repo ROOT] [--base SHA]
  rust-workspaces.py plan [--repo ROOT] [--base SHA] [--own-only | --reads-only]
  rust-workspaces.py run ROOT [--repo ROOT] [--shard K/N]

Only cmux-tui's own workspace had PR clippy (cmux-tui-spec.yml), and the
workspaces beside it (optchat-chief, the cmux-tui FFI and host crates with a
[workspace] of their own, cmux-next-ios/rust, the cloud server, ...) had no PR
clippy or tests at all, or only a dispatch or fleet run. .github/rust-workspaces.toml
lists every workspace and says how it is checked.

`check` fails when that list and the tree disagree: a workspace with no entry,
an entry for something that is not a workspace, or a `covered_by` workflow that
does not name its root. Every command first fails on a tracked Cargo.toml that does
not parse (a key a merge left twice), one `::error file=…,line=…` per manifest. `plan` prints, as JSON for a job matrix, the `run = true`
workspaces a change between --base and HEAD reaches: a file under the workspace,
or under a package it uses by path (any dependency kind of its own members; normal
and build dependencies further down), the manifest such a package inherits from, a
file those packages' sources read from elsewhere in the tree (an `include_str!`,
`include_bytes!` or `CARGO_MANIFEST_DIR` join of a literal path, or any "../..."
literal naming a tracked path), or a path in the entry's `inputs`. With no usable base, or when the list or
this check changes, it plans every one. With --own-only (pull requests since 2026-11-21) it plans a
workspace only when the change touches its own packages, a file those read from elsewhere or its `inputs`,
not a path dependency: a feat-cmux-next push still plans the whole reach, so a red a dependency causes
shows on the tip (CI 10x: 1.9% of pull request runner-minutes went to the cmux-tui crate and sample
workspaces with no red only they caught in a week, 1.11% to optchat-chief for 0.26%). With --reads-only (a pull
request into feat-cmux-next, which skips this workflow's jobs: affected-jobs.json pull_request_skip) it plans a
workspace only when the change touches a file its own packages read by literal path from outside their tree (an
include_str! target): a Swift author never thinks of the Rust test that compares their file, and the post-merge
batch found it only after the merge (#53827 changed DaemonLanePolicy.swift, which cmux-mobile-host's
mirrors_the_swift_allowlist reads; base went red until #53860). `run` lints and tests one workspace:
`cargo clippy --workspace --all-targets -- -D warnings`, then the tests, with --locked when it tracks a
Cargo.lock; both run, and either failing fails it. With the pinned cargo-nextest on PATH (the workflow installs
scripts/ci/install-nextest.sh's) the tests are `cargo nextest run --workspace`, every test binary at once, then
`cargo test --workspace --doc` for the doctests nextest does not run; without it, `cargo test --workspace`.
`cargo test` runs one test binary at a time: cmux-next-ios/rust spent 19.6 of its 23.9 min there, answer_latency
(253 s) and roaming (130 s) each holding every other binary back (cmux#54206, job 141235613712, 2026-11-29).

A `covered_by` or `skip` workflow that only a person starts (its only trigger is workflow_dispatch, or a
workflow_call nobody makes) fails `check`: cmux-tui's own workspace said cmux-tui-spec.yml covers it, that one runs
the acpmux crates, and the workflow with `cargo test --workspace` was dispatch-only, so 6,700 of cmux-tui-core's
6,900 tests ran nowhere and 19 of them were red (2026-12-25). An entry with `shards` runs in that many jobs, on a
pull request only for the packages a change touches and the packages that use them. Its `known_red` file names the
tests that are red today, each with a reason and an owner: they do not fail a run, a listed test that passes again
does, and `check --base` refuses a list longer than the base's.
"""

from __future__ import annotations

import argparse
import contextlib
from fnmatch import fnmatch
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import tomllib


LIST = ".github/rust-workspaces.toml"
# cargo-fuzz workspaces: cmux-tui/crates/<crate>/fuzz has a [workspace] of its own and builds only on nightly with
# cargo-fuzz. .github/workflows/fuzz-pr.yml and fuzz-sanitizer-nightly.yml run every one (scripts/fuzz/fuzzctl.py
# finds them), so a new fuzz dir needs no entry in LIST.
FUZZ_ROOT = re.compile(r"^cmux-tui/crates/[^/]+/fuzz$")
# A change to these plans every workspace.
EVERYTHING = frozenset({
    LIST,
    ".github/scripts/rust-workspaces.py",
    ".github/scripts/test_rust_workspaces.py",
    ".github/workflows/rust-workspaces.yml",
    ".github/actions/setup-cmux-tui-rust/action.yml",
    ".github/actions/runner-cargo-home/action.yml",
    ".github/actions/runner-cargo-home/runner-cargo-home.sh",
    "cmux-tui/rust-toolchain.toml",
})
DEPENDENCY_TABLES = ("dependencies", "dev-dependencies", "build-dependencies")
# A literal path a source file reads: include_str!("p"), include_bytes!(concat!("p", ...)),
# relative to the file; or env!("CARGO_MANIFEST_DIR") joined with "p", relative to the package.
INCLUDE = re.compile(r'include_(?:str|bytes)!\(\s*(concat!\(\s*)?"([^"]+)"')
# Any other "../..." string literal: a helper's join or a build script's const. It counts
# when it names a tracked path from the source's directory or one above it.
AFFECTED_READS = re.compile(r"//\s*affected-reads:([^\n]*)")
PARENT_LITERAL = re.compile(r'"((?:\.\./)+[^"\s{}*]+)"')
MANIFEST_DIR = re.compile(
    r'(?:env!\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*\)?\s*\.join\(\s*|concat!\(\s*env!\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*|\bmanifest_path\(\s*)"([^"]+)"')


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout


class BadManifest:
    """A tracked Cargo.toml tomllib (and so cargo) cannot read, e.g. a key a merge left twice."""

    def __init__(self, path: str, error: tomllib.TOMLDecodeError):
        self.path = path
        # Python 3.14 has error.lineno; older ones put "(at line N, column M)" in the message.
        found = re.search(r"\(at line (\d+), column \d+\)", str(error))
        self.line = getattr(error, "lineno", None) or (int(found.group(1)) if found else 0)
        self.message = getattr(error, "msg", None) or str(error)

    def annotation(self) -> str:
        where = f"file={self.path},line={self.line}" if self.line else f"file={self.path}"
        return f"::error {where},title=Cargo.toml does not parse::{self.path}:{self.line}: {self.message}"


class ManifestsUnreadable(Exception):
    def __init__(self, manifests: list[BadManifest]):
        super().__init__(", ".join(f"{m.path}:{m.line}" for m in manifests))
        self.manifests = manifests


def _posix_join_norm(base: str, rel: str) -> str:
    if rel.startswith("/"):
        return posixpath.normpath(rel)
    return posixpath.normpath(rel if base == "." else f"{base}/{rel}")


class Tree:
    """The tracked Cargo manifests of a checkout."""

    def __init__(self, repo: Path):
        self.repo = repo
        self._repo_str = str(repo)
        tracked = [path for path in git(repo, "ls-files", "-z").split("\0") if path]
        self.sources = [path for path in tracked if path.endswith(".rs")]
        parents: set[str] = {"."} if tracked else set()
        for path in tracked:
            idx = path.rfind("/")
            while idx != -1:
                parent = path[:idx]
                if parent in parents:
                    break
                parents.add(parent)
                idx = parent.rfind("/")
        self.tracked = set(tracked) | parents
        self._sources_by_dir: dict[str, list[str]] | None = None
        self._source_reads_cache: dict[tuple[str, str], tuple[str, ...]] = {}
        self._members_cache: dict[str, frozenset[str]] = {}
        self._reach_cache: dict[str, frozenset[str]] = {}
        self._sub_roots: dict[str, tuple[str, ...]] = {}
        self._excludes_cache: dict[str, tuple[tuple[str, str], ...]] = {}
        self.manifests: dict[str, dict] = {}
        unreadable = []
        repo_str = self._repo_str
        for path in tracked:
            if path == "Cargo.toml" or path.endswith("/Cargo.toml"):
                try:
                    with open(os.path.join(repo_str, path), "rb") as fh:
                        parsed = tomllib.load(fh)
                except OSError:
                    continue
                except tomllib.TOMLDecodeError as error:
                    unreadable.append(BadManifest(path, error))
                    continue
                parent = path[:-11] if len(path) > 10 else "."
                self.manifests[parent] = parsed
        if unreadable:
            raise ManifestsUnreadable(unreadable)

    def workspace_above(self, directory: str) -> str | None:
        """The nearest directory above `directory` whose manifest has a [workspace] table."""
        if directory == ".":
            return None
        cur = directory
        manifests = self.manifests
        while True:
            idx = cur.rfind("/")
            cur = cur[:idx] if idx != -1 else "."
            manifest = manifests.get(cur)
            if manifest is not None and "workspace" in manifest:
                return cur
            if idx == -1:
                return None

    def workspace_named(self, directory: str) -> str | None:
        """The workspace the package's own `package.workspace` names (cmux-rd-ffi: "../cmux-app-ffi"), which cargo
        takes over the nearest one above it (cmux#42082 review F1)."""
        named = self.manifests.get(directory, {}).get("package", {}).get("workspace")
        return _posix_join_norm(directory, named) if isinstance(named, str) else None

    def excluded(self, root: str, directory: str) -> bool:
        if not under(directory, root):
            return False  # a member beside the root ("../x") is outside every `exclude` entry
        excludes = self._excludes_cache.get(root)
        if excludes is None:
            excludes = tuple(
                (stripped, stripped + "/")
                for raw in self.manifests[root]["workspace"].get("exclude", [])
                for stripped in (raw.rstrip("/"),)
            )
            self._excludes_cache[root] = excludes
        if not excludes:
            return False
        if root == ".":
            relative = directory
        elif directory == root:
            relative = "."
        else:
            relative = directory[len(root) + 1:]
        return any(relative == exact or relative.startswith(prefix) for exact, prefix in excludes)

    def roots(self) -> set[str]:
        """Every workspace: a [workspace] manifest, or a package outside every workspace."""
        found = set()
        for directory, manifest in self.manifests.items():
            if "workspace" in manifest:
                found.add(directory)
            elif "package" in manifest:
                if isinstance(manifest["package"].get("workspace"), str):
                    continue  # a member of the workspace it names (cmux-rd-ffi names ../cmux-app-ffi)
                above = self.workspace_above(directory)
                if above is None or self.excluded(above, directory):
                    found.add(directory)
        return found

    def members(self, root: str) -> set[str]:
        """The package directories of the workspace at `root`."""
        cached = self._members_cache.get(root)
        if cached is not None:
            return set(cached)
        manifest = self.manifests[root]
        table = manifest.get("workspace")
        found = {root} if "package" in manifest else set()
        if table is not None:
            # Normalized: a member may sit beside the root (cmux-app-ffi's members are "../cmux-rd-ffi" and its siblings).
            patterns = [_posix_join_norm(root, member) for member in table.get("members", [])]
            for directory, other in self.manifests.items():
                if "package" in other and any(fnmatch(directory, pattern) for pattern in patterns) \
                        and not self.excluded(root, directory):
                    found.add(directory)
        self._members_cache[root] = frozenset(found)
        return found

    def path_dependencies(self, directory: str, kinds: tuple[str, ...]) -> set[str]:
        """Directories of the path dependencies the package at `directory` names in `kinds`."""
        manifest = self.manifests.get(directory, {})
        tables = [manifest.get(kind, {}) for kind in kinds]
        for target in manifest.get("target", {}).values():
            tables += [target.get(kind, {}) for kind in kinds]
        found = set()
        for table in tables:
            for name, spec in table.items():
                if not isinstance(spec, dict):
                    continue
                base = directory
                if spec.get("workspace") is True:
                    # Inherited from the package's workspace: its own manifest when it is the root.
                    base = directory if "workspace" in manifest else (self.workspace_named(directory)
                                                                      or self.workspace_above(directory) or directory)
                    spec = self.manifests.get(base, {}).get("workspace", {}).get("dependencies", {}).get(name, {})
                    if not isinstance(spec, dict):
                        continue
                if "path" in spec:
                    found.add(_posix_join_norm(base, spec["path"]))
        return found

    def reach(self, root: str) -> set[str]:
        """The workspace's root and members, and every package directory they use by path."""
        cached = self._reach_cache.get(root)
        if cached is not None:
            return set(cached)
        members = self.members(root)
        seen = members | {root}
        manifest = self.manifests[root]
        queue = [(member, DEPENDENCY_TABLES) for member in members]
        for spec in manifest.get("patch", {}).values():
            for patched in spec.values():
                if isinstance(patched, dict) and "path" in patched:
                    # A patched crate builds like a dependency: its own path and `{ workspace = true }` dependencies
                    # are this workspace's too (cmux#41767 review class: cmux-next-ios/rust patches smoltcp).
                    directory = _posix_join_norm(root, patched["path"])
                    if directory not in seen:
                        seen.add(directory)
                        queue.append((directory, ("dependencies", "build-dependencies")))
        while queue:
            directory, kinds = queue.pop()
            for dependency in self.path_dependencies(directory, kinds):
                if dependency not in seen:
                    seen.add(dependency)
                    queue.append((dependency, ("dependencies", "build-dependencies")))
        self._reach_cache[root] = frozenset(seen)
        return seen

    def read_paths(self, directories: set[str], built_only: set[str] = frozenset(),
                   inner: set[str] = frozenset()) -> set[str]:
        """Repository paths outside `directories`' own trees that their Rust sources read by literal path. A file
        inside a nested workspace below one of them is outside its own tree, so it counts (cmux#41767 review F2:
        `include_str!("../tool/data.txt")` in solo read a file of the nested solo/tool workspace).

        In `built_only` (the path dependencies, not the workspace's own packages) only what the workspace builds
        counts: their tests/, benches/ and examples/ are built by their own workspace's `cargo test`, never by this
        one's. cmux-action-catalog's tests join CARGO_MANIFEST_DIR with "../../.." (the repository root), which
        read as a read of the whole tree and planned five workspaces that use it on every change."""
        if self._sources_by_dir is None:
            by_dir: dict[str, list[str]] = {".": list(self.sources)}
            for source in self.sources:
                idx = source.rfind("/")
                while idx != -1:
                    parent = source[:idx]
                    by_dir.setdefault(parent, []).append(source)
                    idx = parent.rfind("/")
            self._sources_by_dir = by_dir
        found = set()
        repo_str = self._repo_str
        tracked = self.tracked
        for directory in directories:
            candidates = self._sources_by_dir.get(directory)
            if not candidates:
                continue
            inner_below = [other for other in inner if other != directory and under(other, directory)] if inner else ()
            is_built_only = directory in built_only
            prefix_len = 0 if directory == "." else len(directory) + 1
            for source in candidates:
                if not self.owns(directory, source):
                    continue
                # `inner`: the package directories below this one (a workspace root that is a package too, as
                # cmux-next-ios/rust is): their sources are theirs, not this package's.
                if inner_below and any(under(source, other) for other in inner_below):
                    continue
                if is_built_only:
                    rel = source[prefix_len:]
                    slash = rel.find("/")
                    first = rel if slash == -1 else rel[:slash]
                    if first in ("tests", "benches", "examples"):
                        continue
                cache_key = (directory, source)
                cached = self._source_reads_cache.get(cache_key)
                if cached is None:
                    try:
                        with open(os.path.join(repo_str, source), "rb") as fh:
                            raw = fh.read()
                    except OSError:
                        cached = ()
                    else:
                        has_inc = b"include_" in raw
                        has_md = b"CARGO_MANIFEST_DIR" in raw or b"manifest_path(" in raw
                        has_par = b"../" in raw
                        if not (has_inc or has_md or has_par):
                            cached = ()
                        else:
                            text = raw.decode("utf-8", errors="replace")
                            slash_idx = source.rfind("/")
                            source_parent = source[:slash_idx] if slash_idx != -1 else "."
                            # A concat! prefix may stop inside a file name: watch its directory.
                            paths: set[str] = set()
                            if has_inc:
                                for prefix, literal in INCLUDE.findall(text):
                                    if prefix and not literal.endswith("/"):
                                        ls = literal.rfind("/")
                                        lit_dir = literal[:ls] if ls != -1 else "."
                                        lit_clean = lit_dir.lstrip("/")
                                    else:
                                        lit_clean = literal.lstrip("/")
                                    paths.add(_posix_join_norm(source_parent, lit_clean))
                            joined = MANIFEST_DIR.findall(text) if has_md else []
                            if joined:
                                for literal in joined:
                                    paths.add(_posix_join_norm(directory, literal.lstrip("/")))
                            # A CARGO_MANIFEST_DIR join is read from the package above; read again from the source's own
                            # directories, its "../../.." named whole trees (cmux-tui, cmux-next-ios) no file reads, so every
                            # change under them planned the workspace on a landing head.
                            if has_par:
                                joined_set = set(joined) if joined else ()
                                par_lits = set(PARENT_LITERAL.findall(text)) - joined_set if joined_set else set(PARENT_LITERAL.findall(text))
                                if par_lits:
                                    bases = [source_parent]
                                    cur_b = source_parent
                                    if cur_b != ".":
                                        while True:
                                            b_idx = cur_b.rfind("/")
                                            if b_idx == -1:
                                                bases.append(".")
                                                break
                                            cur_b = cur_b[:b_idx]
                                            bases.append(cur_b)
                                    for literal in par_lits:
                                        for base in bases:
                                            path = _posix_join_norm(base, literal)
                                            if path in tracked:
                                                paths.add(path)
                            if "." in paths:
                                paths = (paths - {"."}) | set(self.root_reads(text))
                            cached = tuple(path for path in paths if not path.startswith(".."))
                    self._source_reads_cache[cache_key] = cached
                for path in cached:
                    if not self._owns_any(directories, path):
                        found.add(path)
        return found

    def root_reads(self, text: str) -> list[str]:
        """What a source that names the repository root (CARGO_MANIFEST_DIR/../../..) reads under it: the paths
        its `// affected-reads: PATH...` comments list (`none`: no repo path), else "." (every path); a listed
        path that does not exist reads as ".". The same rule as scripts/ci/cargo_affected.py's root_reads: a
        root reference read as the whole tree ran this workflow's cmux-app-ffi, cmux-remote-browser-host, cloud
        server, ssh-terminal and optchat-chief jobs on 325 of 327 merged pull requests (2026-11-17)."""
        listed = " ".join(AFFECTED_READS.findall(text)).split()
        if not listed:
            return ["."]
        if listed == ["none"]:
            return []
        return sorted(set(listed)) if all(
            (p.rstrip("/") in self.tracked or (self.repo / p).exists()) for p in listed
        ) else ["."]

    def _owns_any(self, directories: set[str], path: str) -> bool:
        """True iff any `d` in `directories` satisfies `self.owns(d, path)`, in O(path_depth) lookups."""
        if not hasattr(self, "_roots"):
            self._roots = self.roots()
        roots = self._roots
        cur = path
        while True:
            if cur in directories:
                return True
            if cur in roots:
                return False
            if cur == ".":
                return False
            idx = cur.rfind("/")
            cur = cur[:idx] if idx != -1 else "."

    def owns(self, directory: str, path: str) -> bool:
        """`path` is in `directory`'s tree with no other workspace root in between: a Cargo.toml below it with a
        [workspace] of its own, or in a workspace's `exclude`, starts another workspace with its own lock, and a
        change there is that one's (the cmux#41742 review's F1 class)."""
        if not under(path, directory):
            return False
        if not hasattr(self, "_roots"):
            self._roots = self.roots()
        sub = self._sub_roots.get(directory)
        if sub is None:
            sub = tuple(root for root in self._roots if root != directory and under(root, directory))
            self._sub_roots[directory] = sub
        return not any(under(path, root) for root in sub)

    def readers(self, root: str, paths: list[str]) -> list[str] | None:
        """The packages of the workspace at `root` a reads-only change can fail: each member whose own sources read
        a changed path from outside its tree, and every member that depends on one of those (any dependency kind,
        through other members). Their names, sorted, for `cargo ... -p`; None (the whole workspace) when a selected
        package has no name, or when every member is selected anyway."""
        members = self.members(root)
        hit = {d for d in members
               if any(under(path, read) for path in paths for read in self.read_paths({d}, inner=members))}
        return self.with_users(members, hit) if hit else None

    def whole_tree(self, root: str, read: str) -> bool:
        """`read` names the repository, one of its top directories, the workspace at `root` or a directory of its
        packages: a source scan (a test that walks every file), not a file the package is built or tested with."""
        return "/" not in read or under(root, read) or any(d != read and under(d, read) for d in self.members(root))

    def scanning(self, root: str, paths: list[str]) -> list[str]:
        """The packages of the workspace at `root` whose own tests walk a whole tree that holds one of `paths`."""
        members = self.members(root)
        return sorted(name for d in members if (name := self.package_name(d))
                      and any(self.whole_tree(root, read) and under(path, read)
                              for read in self.read_paths({d}, inner=members) for path in paths))

    def package_name(self, directory: str) -> str:
        return self.manifests.get(directory, {}).get("package", {}).get("name", "")

    def touched(self, root: str, paths: list[str]) -> list[str] | None:
        """The packages of the workspace at `root` a change to `paths` can fail: each member that owns or reads a
        changed path, or uses a package outside the workspace that does, and every member that depends on one of
        those. [] when there is none; None (the whole workspace) also when its lock, manifest, toolchain or
        test settings change. A package that walks a whole tree is not one of them (`scanning`): five of cmux-tui's
        247 do, and with them each of 119 merged pull requests tested the workspace, 58 of which changed no file in
        it (2026-12-25)."""
        members = self.members(root)
        shared = [f"{root}/{name}" for name in ("Cargo.toml", "Cargo.lock", "rust-toolchain.toml", ".cargo", ".config")]
        homes: dict[str, set[str]] = {}
        for member in members:
            for home in self.source_homes(member):
                homes.setdefault(home, set()).add(member)
        hit = set()
        for path in paths:
            if any(under(path, name) for name in shared):
                return None
            # The nearest one: a member inside another member's directory owns its files alone.
            home = max((d for d in homes if self.owns(d, path)), key=len, default=None)
            hit |= homes.get(home, set())
        for member in members - hit:
            outside = {d for d in self.reach_of(member) if d not in members}
            reads = [read for read in self.read_paths({member}, inner=members) if not self.whole_tree(root, read)]
            if any(self.owns(d, path) for d in outside for path in paths) \
                    or any(under(path, read) for path in paths for read in reads):
                hit.add(member)
        return self.with_users(members, hit) if hit else []

    def source_homes(self, member: str) -> set[str]:
        """The directories that hold the package's sources: its own, and the one of a target whose `path` is in
        another package's (cmux-tui-lib builds crates/cmux-tui/src)."""
        manifest = self.manifests.get(member, {})
        targets = [manifest.get("lib", {})]
        for kind in ("bin", "test", "bench", "example"):
            targets += manifest.get(kind, [])
        return {member} | {os.path.dirname(os.path.normpath(f"{member}/{target['path']}")) for target in targets
                           if str(target.get("path", "")).startswith("../")}

    def reach_of(self, directory: str) -> set[str]:
        """The package at `directory` and every path dependency of its normal and build dependencies."""
        found, queue = {directory}, [directory]
        while queue:
            package = queue.pop()
            kinds = DEPENDENCY_TABLES if package == directory else ("dependencies", "build-dependencies")
            for dependency in self.path_dependencies(package, kinds) - found:
                found.add(dependency)
                queue.append(dependency)
        return found

    def with_users(self, members: set[str], hit: set[str]) -> list[str] | None:
        """The names of the packages in `hit` and of every member that depends on one, None for all of them."""
        users: dict[str, set[str]] = {d: set() for d in members}
        for member in members:
            for dependency in self.path_dependencies(member, DEPENDENCY_TABLES):
                if dependency in users:
                    users[dependency].add(member)
        selected, queue = set(hit), list(hit)
        while queue:
            for user in users[queue.pop()]:
                if user not in selected:
                    selected.add(user)
                    queue.append(user)
        names = [self.manifests.get(d, {}).get("package", {}).get("name") for d in selected]
        if selected == members or not all(isinstance(name, str) and name for name in names):
            return None
        return sorted(names)

    def uses_package(self, directories: set[str], name: str) -> bool:
        return any(self.manifests.get(d, {}).get("package", {}).get("name") == name for d in directories)


def load_list(repo: Path) -> list[dict]:
    return tomllib.loads((repo / LIST).read_text(encoding="utf-8")).get("workspace", [])


# A test job a person never starts: `on:` with nothing but workflow_dispatch, or a workflow_call no workflow makes.
TRIGGER = re.compile(r"^  ([a-z_]+):", re.M)
WORKFLOW_FILE = re.compile(r"\b([\w.-]+\.yml)\b")


def triggers(text: str) -> set[str]:
    """The events in a workflow's `on:` block."""
    block = re.search(r"^on:[ \t]*(.*)\n((?:[ \t#].*\n|\n)*)", text, re.M)
    if not block:
        return set()
    return set(re.findall(r"[a-z_]+", block[1].split("#")[0])) | set(TRIGGER.findall(block[2]))


def runs_by_itself(repo: Path, name: str, seen: frozenset[str] = frozenset()) -> bool:
    """Whether the workflow file `name` starts without a person: on an event, or called by one that does."""
    folder = repo / ".github/workflows"
    try:
        events = triggers((folder / name).read_text(encoding="utf-8"))
    except OSError:
        return False
    if events - {"workflow_dispatch", "workflow_call"}:
        return True
    if "workflow_call" not in events:
        return False
    call = f"uses: ./.github/workflows/{name}"
    return any(runs_by_itself(repo, other.name, seen | {name}) for other in sorted(folder.glob("*.yml"))
               if other.name not in seen | {name} and call in other.read_text(encoding="utf-8"))


def known_red(repo: Path, entry: dict) -> list[dict]:
    """The tests the entry's `known_red` file lists."""
    path = entry.get("known_red")
    return tomllib.loads((repo / path).read_text(encoding="utf-8")).get("test", []) if path else []


def known_red_problems(repo: Path, entry: dict, base: str) -> list[str]:
    path = entry["known_red"]
    if not (repo / path).is_file():
        return [f"{path} (known_red of {entry['root']}) does not exist"]
    tests = known_red(repo, entry)
    problems = [f"{path}: {test.get('name') or 'a test'} needs {key}" for test in tests
                for key in ("package", "name", "why", "owner", "since") if not str(test.get(key, "")).strip()]
    names = [(test.get("package"), test.get("name")) for test in tests]
    problems += [f"{path}: {name} is listed more than once" for name in sorted({n for p, n in names
                                                                               if names.count((p, n)) > 1})]
    if base:
        try:
            before = tomllib.loads(git(repo, "show", f"{base}:{path}")).get("test", [])
        except (subprocess.CalledProcessError, tomllib.TOMLDecodeError):
            return problems
        added = set(names) - {(test.get("package"), test.get("name")) for test in before}
        problems += [f"{path}: {name} is new on the list, which only gets shorter: fix the test, or what it found"
                     for _, name in sorted(added)]
    return problems


def check(repo: Path, base: str = "") -> list[str]:
    """What is wrong with the list, one line each."""
    tree = Tree(repo)
    entries = load_list(repo)
    problems = []
    listed = [entry.get("root", "") for entry in entries]
    for root in sorted({r for r in listed if listed.count(r) > 1}):
        problems.append(f"{root} is listed more than once")
    actual = tree.roots()
    for root in sorted(r for r in actual - set(listed) if not FUZZ_ROOT.match(r)):
        problems.append(f"{root} is a Cargo workspace with no entry in {LIST}: add one with run = true, "
                        "covered_by = \"<workflow>\" or skip = \"<why>\"")
    for entry in entries:
        root = entry.get("root", "")
        if root not in actual:
            problems.append(f"{root!r} in {LIST} is not a Cargo workspace root")
            continue
        kinds = [key for key in ("run", "covered_by", "skip") if key in entry]
        if len(kinds) != 1 or entry.get("run") is False:
            problems.append(f"{root} needs exactly one of run = true, covered_by or skip")
        elif kinds == ["covered_by"]:
            workflow = repo / entry["covered_by"]
            if not workflow.is_file() or root not in workflow.read_text(encoding="utf-8"):
                problems.append(f"{root}: {entry['covered_by']} does not exist or does not name {root}")
            elif not runs_by_itself(repo, workflow.name):
                problems.append(f"{root}: {entry['covered_by']} runs only when a person starts it, so nothing checks "
                                f"{root}")
        elif kinds == ["skip"]:
            problems += [f"{root}: its reason names {name}, which runs only when a person starts it"
                         for name in WORKFLOW_FILE.findall(entry["skip"]) if not runs_by_itself(repo, name)]
        if "known_red" in entry:
            problems += known_red_problems(repo, entry, base)
        if "elsewhere" in entry:
            problems += elsewhere_problems(repo, tree, entry)
    return problems


def changed(repo: Path, base: str) -> list[str] | None:
    """Paths changed since `base`, or None when there is no usable base."""
    if not base or set(base) == {"0"}:
        return None
    try:
        git(repo, "cat-file", "-e", f"{base}^{{commit}}")
    except subprocess.CalledProcessError:
        print(f"rust-workspaces: base {base} is not in this checkout; planning every workspace", file=sys.stderr)
        return None
    return [path for path in git(repo, "diff", "--name-only", "-z", base, "HEAD").split("\0") if path]


def under(path: str, directory: str) -> bool:
    """`path` is `directory` or inside it."""
    return directory == "." or path == directory or path.startswith(directory + "/")


def plan(
    repo: Path,
    base: str,
    own_only: bool = False,
    reads_only: bool = False,
    only_root: str | None = None,
    shards: bool = False,
) -> list[dict]:
    return plan_paths(repo, changed(repo, base), own_only=own_only, reads_only=reads_only, only_root=only_root,
                      shards=shards)


def plan_paths(
    repo: Path,
    paths: list[str] | None,
    own_only: bool = False,
    reads_only: bool = False,
    only_root: str | None = None,
    shards: bool = False,
) -> list[dict]:
    """The `run = true` workspaces these changed paths reach (None: every one). scripts/ci/affected_tests.py
    plans the same workspaces for a change, so `cmux-ci test --affected` runs what this workflow would.
    OWN_ONLY: a workspace counts only when a path is its own (its packages, what they read, its `inputs`), not a
    path dependency's; the build still uses the whole reach.
    READS_ONLY: a workspace counts only when a path is a file its own packages read from outside their tree (not its
    own files, its `inputs` or the planner's own files): the workspaces a pull request into feat-cmux-next tests.
    SHARDS: also the entries with `shards`, one job for each part. On a pull request (OWN_ONLY or READS_ONLY) those
    test the packages the change touches and their users; a caller that plans cmux-tui's crates itself
    (affected_tests.py) leaves them out."""
    tree = Tree(repo)
    if paths is not None and not reads_only and any(path in EVERYTHING for path in paths):
        paths = None
    jobs = []
    for entry in load_list(repo):
        if entry.get("run") is not True:
            continue
        root = entry["root"]
        if only_root and root != only_root:
            continue
        if entry.get("shards"):
            packages = None
            if shards and paths is not None:
                packages = tree.touched(root, paths)
                if not (own_only or reads_only):
                    # After the merge: every package when the change touches one, else the ones that scan it.
                    packages = None if packages != [] else tree.scanning(root, paths)
                if packages:
                    packages = [name for name in packages if name not in elsewhere(entry)]
            if shards and packages != []:
                jobs += shard_jobs(job(tree, entry, tree.reach(root), packages), entry["shards"])
            continue
        reach = tree.reach(root)
        if paths is not None:
            own = tree.members(root) | {root}
            if reads_only:
                if not any(under(path, read) for path in paths for read in tree.read_paths(own)):
                    continue
                # Only the packages that read the change and the members that use them: a data file one test
                # reads ran clippy and every test of the whole workspace (CMUX-1165; Leo: "Yes, we can go deeper
                # into tests and such"). The push and the post-merge batch plan without --reads-only: the whole
                # workspace there.
                jobs.append(job(tree, entry, reach, tree.readers(root, paths)))
                continue
            scope = own if own_only else reach
            # A dependency outside the workspace may inherit from its own workspace's manifest.
            watched = scope | {f"{above}/Cargo.toml" for above in map(tree.workspace_above, scope) if above}
            # Files named explicitly (read by literal path, or listed as inputs) count wherever they are, inside a
            # nested workspace too: no workspace boundary stops a file a source reads (cmux#41767 review F2).
            if not any(tree._owns_any(watched, path) for path in paths) \
                    and not any(under(path, named) for path in paths for named in entry.get("inputs", [])):
                read_set = tree.read_paths(scope, built_only=scope - own)
                if not any(under(path, named) for path in paths for named in read_set):
                    continue
        jobs.append(job(tree, entry, reach))
    return jobs


def job(tree: Tree, entry: dict, reach: set[str], packages: list[str] | None = None) -> dict:
    """One matrix entry. `packages`: the packages `run --packages` checks, space-separated; empty, the workspace."""
    return {
        "root": entry["root"],
        "name": entry["root"],
        "shard": "",
        "ghostty": tree.uses_package(reach, "ghostty-vt-sys"),
        "apt": " ".join(entry.get("apt", [])),
        "packages": " ".join(packages or []),
    }


def elsewhere(entry: dict) -> list[str]:
    """The packages of the entry whose tests another workflow runs."""
    return entry.get("elsewhere", {}).get("packages", [])


def elsewhere_problems(repo: Path, tree: Tree, entry: dict) -> list[str]:
    """What is wrong with the entry's `elsewhere`: a workflow that does not start by itself, or does not test one."""
    path = entry["elsewhere"].get("workflow", "")
    workflow = repo / path
    if not path or not workflow.is_file() or not runs_by_itself(repo, workflow.name):
        return [f"{entry['root']}: elsewhere names {path or 'no workflow'}, which does not exist or runs only when a "
                "person starts it"]
    text = workflow.read_text(encoding="utf-8")
    names = {tree.package_name(d) for d in tree.members(entry["root"])}
    return [f"{entry['root']}: elsewhere names {name}, which " +
            ("is no package of it" if name not in names else f"{path} does not test (no `-p {name}`)")
            for name in elsewhere(entry) if name not in names or not re.search(rf"-p {re.escape(name)}(?![\w-])", text)]


def shard_jobs(whole: dict, count: int) -> list[dict]:
    """`whole` in `count` parts. No space in a part's name: the post-merge batch probes a red job by it."""
    return [{**whole, "name": f"{whole['root']}:{part}-of-{count}", "shard": f"{part}/{count}"}
            for part in range(1, count + 1)]


# The words every spelling of cargo's stale-lock refusal ends with (scripts/cmux-next/cargo-locks.py knows them all).
STALE_LOCK_HINT = "--locked was passed"


# A test binary that prints nothing for this long is hung, not slow: cmux-next-ios/rust's services_over_webrtc and
# roaming.rs's blackout tests printed "has been running for over 60 seconds" and then nothing until the job's
# 45-minute timeout cancelled it (jobs 141040688725, 141077610801, 141103478077, 141220251141; 2026-11-28/29). The
# slowest green binary in those logs took 131 s. Only the test phase is watched: a cold compile can be quiet longer.
TEST_STALL_S = 600
TEST_PHASE = re.compile(r"^\s*(Running|Doc-tests) ")
LONG_TEST = re.compile(r"^test (\S+) has been running for over \d+ seconds")
TEST_DONE = re.compile(r"^test (\S+) \.\.\. ")


def test_stall_s(env: dict[str, str]) -> float:
    try:
        return float(env.get("RUST_WORKSPACES_TEST_STALL_S", "") or TEST_STALL_S)
    except ValueError:
        return TEST_STALL_S


def run_cargo(command: list[str], cwd: Path, env: dict[str, str], write=None,
              testing: bool = False) -> tuple[int, list[str]]:
    """Run COMMAND with its output passed on as it comes (to WRITE, else stderr). Returns its exit code and the lines
    that name a lock cargo refused to update under --locked: the only lines a failed run's cause needs. Once cargo runs
    test binaries (or at once, TESTING: COMMAND is one), a silence of test_stall_s() ends it red, naming the tests
    still running, instead of waiting out the job."""
    write = write or (lambda text: (sys.stderr.write(text), sys.stderr.flush()))
    refusals: list[str] = []
    stall_s = test_stall_s(env)
    lines: queue.Queue[str | None] = queue.Queue()
    with subprocess.Popen(command, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                          errors="replace", start_new_session=True) as proc:
        def pump() -> None:
            assert proc.stdout is not None
            for line in proc.stdout:
                lines.put(line)
            lines.put(None)
        threading.Thread(target=pump, daemon=True).start()
        long_running: dict[str, None] = {}
        while True:
            try:
                line = lines.get(timeout=stall_s if testing else None)
            except queue.Empty:
                names = ", ".join(long_running) or "the test binary that was running"
                write(f"::error title=rust-workspaces test hang::no output for {stall_s:.0f} s while testing; "
                      f"still running: {names}. Stopped so the job ends red instead of at its timeout.\n")
                stop_group(proc)
                proc.wait()
                return 124, refusals
            if line is None:
                break
            write(line)
            if STALE_LOCK_HINT in line:
                refusals.append(line)
            if TEST_PHASE.match(line):
                testing = True
            if long := LONG_TEST.match(line):
                long_running[long.group(1)] = None
            elif done := TEST_DONE.match(line):
                long_running.pop(done.group(1), None)
        return proc.wait(), refusals


def stop_group(proc: subprocess.Popen) -> None:
    """SIGTERM COMMAND's process group (cargo and the test binary it runs), SIGKILL whatever is left after 10 s."""
    for sig, grace in ((signal.SIGTERM, 10), (signal.SIGKILL, 5)):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            return
        try:
            proc.wait(timeout=grace)
            return
        except subprocess.TimeoutExpired:
            continue


def test_binaries(command: list[str], cwd: Path, env: dict[str, str]) -> tuple[int, list[str], list[dict]]:
    """Build COMMAND's test binaries without running them (`--no-run`). Returns cargo's exit code, its lock
    refusals and one {path, cwd, package} per test executable, from cargo's JSON artifact messages."""
    found: list[dict] = []
    def write(line: str) -> None:
        if not line.startswith("{"):
            sys.stderr.write(line)
            sys.stderr.flush()
            return
        try:
            message = json.loads(line)
        except ValueError:
            return
        if message.get("reason") == "compiler-artifact" and message.get("executable") \
                and message.get("profile", {}).get("test"):
            found.append({"path": message["executable"], "cwd": str(Path(message["manifest_path"]).parent),
                          "package": message.get("package_id", "")})
    rc, refusals = run_cargo([*command, "--no-run", "--message-format=json-render-diagnostics"], cwd, env, write)
    return rc, refusals, found


def run_binaries(binaries: list[dict], env: dict[str, str], jobs: int) -> list[str]:
    """Run each test binary, JOBS at a time, each with run_cargo's stall check; print each one's whole output as one
    group when it ends. Returns the binaries that failed. cmux-next-ios/rust's ~90 binaries took ~17 min one after
    another, most of it a few binaries waiting on timers (answer_latency 262 s, idle_budget and roaming 130 s each;
    job 141220796362), while the runner sat idle."""
    import concurrent.futures

    def one(binary: dict) -> tuple[dict, int, str, float]:
        out: list[str] = []
        start = time.monotonic()
        deps = str(Path(binary["path"]).parent)
        own = {**env, "CARGO_MANIFEST_DIR": binary["cwd"],
               "LD_LIBRARY_PATH": os.pathsep.join(p for p in (deps, env.get("LD_LIBRARY_PATH", "")) if p)}
        rc, _ = run_cargo([binary["path"]], Path(binary["cwd"]), own, out.append, testing=True)
        return binary, rc, "".join(out), time.monotonic() - start

    failed = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        for future in concurrent.futures.as_completed([pool.submit(one, b) for b in binaries]):
            binary, rc, text, took = future.result()
            name = Path(binary["path"]).name
            print(f"::group::{name} ({binary['cwd']}): {'red' if rc else 'green'} in {took:.0f} s", flush=True)
            sys.stdout.write(text)
            print("::endgroup::", flush=True)
            if rc:
                failed.append(name)
                print(f"::error title=rust-workspaces test::{name} failed (exit {rc}); its output is in its group "
                      "above", flush=True)
    return failed


def parallel_test_jobs(entry: dict, env: dict[str, str]) -> int:
    """How many test binaries run at once: the entry's `test_jobs`, unless RUST_WORKSPACES_PARALLEL_TESTS=0
    (vars.CI_RUST_WORKSPACES_PARALLEL_TESTS) turns it off. 0 or 1: plain `cargo test`, one binary after another."""
    if str(env.get("RUST_WORKSPACES_PARALLEL_TESTS", "")).strip() == "0":
        return 0
    try:
        return int(entry.get("test_jobs", 0))
    except (TypeError, ValueError):
        return 0


def warnings_soft(command: list[str], repo: Path) -> list[str]:
    """COMMAND through scripts/ci/warnings_policy.py when CI_WARNINGS=soft (pull requests: warnings never fail
    their compile; Leo, 2026-11-19), else as written."""
    policy = repo / "scripts/ci/warnings_policy.py"
    if os.environ.get("CI_WARNINGS", "").strip().lower() == "soft" and policy.is_file():
        return [sys.executable, str(policy), "run", "--", *command]
    return command


def stale_lock_explained(repo: Path, refusals: list[str]) -> bool:
    """True when REFUSALS hold cargo's stale-lock refusal: cargo-locks.py explain has then printed its cause and fix."""
    if not refusals:
        return False
    explain = [sys.executable, str(Path(__file__).resolve().parents[2] / "scripts/cmux-next/cargo-locks.py"),
               "explain", "-", "--repo", str(repo.resolve())]
    sys.stdout.flush()
    return subprocess.run(explain, input="".join(refusals), text=True).returncode == 0


@contextlib.contextmanager
def short_tmpdir():
    """A scratch directory with a path short enough for a Unix socket (SUN_LEN). /tmp on a shared pool VM can vanish
    for a moment under a neighbour runner's cleanup (FileNotFoundError from mkdtemp, the false reds of 11-26/27):
    recreate it, retry, and fall back to /dev/shm; never fail the job on its own scratch space."""
    last: OSError | None = None
    for attempt in range(6):
        for parent in ("/tmp", "/dev/shm"):
            try:
                os.makedirs(parent, mode=0o1777, exist_ok=True)
                path = tempfile.mkdtemp(prefix="rw.", dir=parent)
            except OSError as error:
                last = error
                continue
            try:
                yield path
            finally:
                shutil.rmtree(path, ignore_errors=True)
            return
        time.sleep(0.5 * (attempt + 1))
    raise last if last else RuntimeError("no scratch directory")


GIB = 1024 ** 3
# One cargo job (a rustc, or a GNU ld linking a test binary) per this many GiB of memory budget.
GIB_PER_JOB = 2


def cgroup_mem_bytes(proc_self_cgroup: Path = Path("/proc/self/cgroup"),
                     cgroup_root: Path = Path("/sys/fs/cgroup")) -> int | None:
    """The smallest memory.max on this process's cgroup v2 path, or None when none is set."""
    try:
        line = next((l for l in proc_self_cgroup.read_text().splitlines() if l.startswith("0::")), None)
    except OSError:
        return None
    if line is None:
        return None
    path = cgroup_root
    limits = []
    for part in [""] + [p for p in line[3:].strip().split("/") if p]:
        path = path / part if part else path
        try:
            value = (path / "memory.max").read_text().strip()
        except OSError:
            continue
        if value.isdigit():
            limits.append(int(value))
    return min(limits) if limits else None


def mem_available_bytes(meminfo: Path = Path("/proc/meminfo")) -> int | None:
    try:
        for line in meminfo.read_text().splitlines():
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) * 1024
    except (OSError, ValueError, IndexError):
        return None
    return None


def cargo_jobs(cores: int, cgroup_bytes: int | None, available_bytes: int | None) -> int:
    """Cargo jobs that fit memory: cores, capped at one per GIB_PER_JOB GiB of the smaller of memory.max and
    MemAvailable. cmux-app-ffi's 122 cmux-layout-reducer-ffi test binaries linked at once with GNU ld lost
    `ld terminated with signal 9 [Killed]` on a pool runner (post-merge batch run 46181076635, 2026-11-28);
    scripts/ci/cargo-groups.sh caps its builds the same way (cmux#65281)."""
    budgets = [b for b in (cgroup_bytes, available_bytes) if b]
    if not budgets:
        return max(1, cores)
    return max(1, min(cores, min(budgets) // (GIB_PER_JOB * GIB)))


def selection(packages: list[str]) -> list[str]:
    """cargo's package selection: `-p NAME` for each named package, else the whole workspace."""
    return [arg for name in packages for arg in ("-p", name)] or ["--workspace"]


def test_commands(locked: list[str], args: list[str], *, nextest: bool, doctests: bool,
                  packages: list[str] = ()) -> list[tuple[str, list[str]]]:
    """The test commands of a workspace (or of `packages` in it): nextest runs its test binaries side by side (cargo
    test runs them one at a time), and `cargo test --doc` the doctests nextest skips, when it has a library to hold
    any."""
    chosen = selection(list(packages))
    if not nextest:
        return [("test", ["cargo", "test", *locked, *chosen, *args])]
    commands = [("test", ["cargo", "nextest", "run", *locked, *chosen, "--no-tests=pass", *args])]
    if doctests:
        commands.append(("doctest", ["cargo", "test", *locked, *chosen, "--doc", *args]))
    return commands


def nextest_name(test: dict) -> str:
    """The nextest filter of one listed test."""
    return f"(package(={test['package']}) & test(={test['name']}))"


def shard_commands(locked: list[str], entry: dict, packages: list[str], shard: str, red: list[dict],
                   doctests: bool) -> list[tuple[str, list[str]]]:
    """The commands of one part (`K/N`) of a sharded entry: its share of the tests, without the known reds, and in
    the first part the doctests, which nextest does not run."""
    chosen = selection(packages)
    if not packages:
        chosen += [arg for name in elsewhere(entry) for arg in ("--exclude", name)]
    profile = ["--cargo-profile", entry["profile"]] if entry.get("profile") else []
    without = ["-E", "not (" + " | ".join(map(nextest_name, red)) + ")"] if red else []
    commands = [("test", ["cargo", "nextest", "run", *locked, *chosen, *profile, "--profile", "ci",
                          "--partition", f"hash:{shard}", "--no-tests=pass", *entry.get("args", []), *without])]
    if doctests and shard.startswith("1/"):
        cargo_profile = ["--profile", entry["profile"]] if entry.get("profile") else []
        commands.append(("doctest", ["cargo", "test", *locked, *chosen, *cargo_profile, "--doc",
                                     *entry.get("args", [])]))
    return commands


# nextest's exit codes: a test failed, and no test matched the filter.
NEXTEST_RED, NEXTEST_NO_TESTS = 100, 4
# A listed test that passes only sometimes is still red: it leaves the list when it passes this often in a row.
KNOWN_RED_RUNS = 3


def known_red_verdict(test: dict, run) -> str:
    """What is wrong with a listed test's entry, "" while it is still red. RUN(test) is nextest's exit code."""
    for _ in range(KNOWN_RED_RUNS):
        code = run(test)
        if code == NEXTEST_RED:
            return ""
        if code == NEXTEST_NO_TESTS:
            return f"{test['name']} does not exist any more: take it off the list"
        if code:
            return f"{test['name']} gave no verdict (nextest exit {code})"
    return f"{test['name']} passes again, {KNOWN_RED_RUNS} times in a row: take it off the list ({test['owner']})"


def has_nextest() -> bool:
    """True when `cargo nextest` runs here (the workflow puts the pinned one on PATH; a local run may not have it)."""
    try:
        return subprocess.run(["cargo", "nextest", "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=60).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def has_lib(cwd: Path, locked: list[str], chosen: list[str] = ()) -> bool:
    """True unless cargo metadata says no workspace package (of `chosen`, when named) has a library: `cargo test
    --doc` refuses a selection with none ("no library targets found"). An unreadable answer runs the doctests."""
    try:
        out = subprocess.run(["cargo", "metadata", *locked, "--no-deps", "--format-version", "1"], cwd=cwd,
                             capture_output=True, text=True, timeout=300)
        packages = json.loads(out.stdout)["packages"] if out.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired, ValueError, KeyError):
        packages = None
    if packages is None:
        return True
    lib_kinds = {"lib", "rlib", "dylib", "proc-macro"}
    named = set(chosen)
    return any(lib_kinds & set(t.get("kind", [])) for pkg in packages if not named or pkg.get("name") in named
               for t in pkg.get("targets", []))


def run(repo: Path, root: str, packages: list[str] = (), shard: str = "") -> int:
    entry = next((entry for entry in load_list(repo) if entry.get("root") == root and entry.get("run") is True), None)
    if entry is None:
        print(f"::error title=rust-workspaces::{root} has no run = true entry in {LIST}")
        return 2
    locked = ["--locked"] if git(repo, "ls-files", "--", f"{root}/Cargo.lock").strip() else []
    args = list(entry.get("args", []))
    packages = list(packages)
    if packages and not shard:
        print(f"{root}: only {', '.join(packages)} (the packages that read the change and the members using them)",
              flush=True)
    if shard and not has_nextest():
        print(f"::error title={root}::a part of a workspace needs cargo-nextest, which is not installed here")
        return 2
    known = [test for test in known_red(repo, entry) if not packages or test["package"] in packages]
    if shard:
        print(f"{root}: part {shard} of {', '.join(packages) or 'every package'}, {len(known)} known red", flush=True)
    doctests = has_lib(repo / root, locked, packages)
    commands = shard_commands(locked, entry, packages, shard, known, doctests) if shard else [
        ("clippy", ["cargo", "clippy", *locked, *selection(packages), "--all-targets", *args, "--", "-D", "warnings"]),
        *test_commands(locked, args, nextest=has_nextest(), doctests=doctests, packages=packages),
    ][0 if entry.get("clippy", True) else 1:]
    red = []
    # Tests that bind Unix sockets under TMPDIR need a path shorter than SUN_LEN.
    with short_tmpdir() as short_tmp:
        env = {**os.environ, "TMPDIR": short_tmp}
        if not env.get("CARGO_BUILD_JOBS"):
            cgroup_bytes, available_bytes = cgroup_mem_bytes(), mem_available_bytes()
            cores = os.cpu_count() or 1
            jobs = cargo_jobs(cores, cgroup_bytes, available_bytes)
            env["CARGO_BUILD_JOBS"] = str(jobs)
            def gib(b: int | None) -> str:
                return f"{b / GIB:.1f}" if b else "none"
            print(f"{root}: CARGO_BUILD_JOBS={jobs} ({cores} cores, memory.max {gib(cgroup_bytes)} GiB, "
                  f"MemAvailable {gib(available_bytes)} GiB, {GIB_PER_JOB} GiB per job)", flush=True)
        test_jobs = parallel_test_jobs(entry, env)
        for name, command in commands:
            print(f"::group::{root}: {' '.join(command)}", flush=True)
            # From the workspace so rustup uses the nearest rust-toolchain.toml.
            # cargo test runs its binaries one after another, so a test_jobs entry builds them (`--no-run`) and runs
            # them side by side here; nextest already does, and refuses cargo's --message-format values.
            if name == "test" and test_jobs > 1 and command[:2] == ["cargo", "test"]:
                rc, refusals, binaries = test_binaries(command, repo / root, env)
                print("::endgroup::", flush=True)
                if rc == 0:
                    print(f"{root}: {len(binaries)} test binaries, {test_jobs} at a time", flush=True)
                    failed = run_binaries(binaries, env, test_jobs)
                    print(f"::group::{root}: doc tests", flush=True)
                    doc_rc, _ = run_cargo([*command, "--doc"], repo / root, env)
                    print("::endgroup::", flush=True)
                    rc = 1 if failed or doc_rc else 0
            else:
                rc, refusals = run_cargo(warnings_soft(command, repo) if name == "clippy" else command, repo / root,
                                         env)
                print("::endgroup::", flush=True)
            if rc:
                red.append(name)
                if stale_lock_explained(repo, refusals):
                    print(f"::error title={root} {name}::a stale Cargo.lock in {root} (cargo --locked refused it; "
                          "the fix is above)")
                else:
                    print(f"::error title={root} {name}::`{' '.join(command)}` failed in {root}")
        if shard.startswith("1/") and "test" not in red:
            for test in known:
                command = ["cargo", "nextest", "run", *locked, "-p", test["package"],
                           *(["--cargo-profile", entry["profile"]] if entry.get("profile") else []),
                           "--profile", "ci", "--no-tests=fail", *args, "-E", nextest_name(test)]
                wrong = known_red_verdict(test, lambda _: run_cargo(command, repo / root, env)[0])
                if wrong:
                    red.append("known red")
                    print(f"::error file={entry['known_red']},title={root} known red::{wrong}")
    green = "tests green" if shard or not entry.get("clippy", True) else "clippy and tests green"
    print(f"rust-workspaces: {root}: " + (f"red ({', '.join(dict.fromkeys(red))})" if red else green))
    return 1 if red else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("check", "plan", "run"))
    parser.add_argument("root", nargs="?")
    parser.add_argument("--repo", type=Path)
    parser.add_argument("--base", default="")
    parser.add_argument("--own-only", action="store_true",
                        help="plan: a workspace only for a change to its own paths, not a path dependency's")
    parser.add_argument("--reads-only", action="store_true",
                        help="plan: a workspace only for a change to a file its own packages read from elsewhere")
    parser.add_argument("--packages", default="",
                        help="run: only these packages (space-separated, plan's `packages`); empty: the workspace")
    parser.add_argument("--shard", default="", help="run: one part of an entry with `shards`, K/N (plan's `shard`)")
    args = parser.parse_args(argv)
    repo = (args.repo or Path(git(Path.cwd(), "rev-parse", "--show-toplevel").strip())).resolve()
    try:
        return dispatch(parser, args, repo)
    except ManifestsUnreadable as unreadable:
        # One line per manifest, file and line, instead of a traceback on the first (cmux#58656:
        # a merge left `url.workspace = true` twice and three jobs died in Python before cargo).
        for manifest in unreadable.manifests:
            print(manifest.annotation())
        return 1


def dispatch(parser: argparse.ArgumentParser, args: argparse.Namespace, repo: Path) -> int:
    if args.command == "check":
        problems = check(repo, args.base.strip())
        for problem in problems:
            print(f"::error title=rust-workspaces list::{problem}")
        if not problems:
            print(f"rust-workspaces: {LIST} lists every Cargo workspace")
        return 1 if problems else 0
    if args.command == "plan":
        print(json.dumps(plan(repo, args.base.strip(), own_only=args.own_only, reads_only=args.reads_only, only_root=args.root,
                              shards=True)))
        return 0
    if not args.root:
        parser.error("run needs a workspace root")
    return run(repo, args.root, args.packages.split(), args.shard.strip())


if __name__ == "__main__":
    sys.exit(main())
