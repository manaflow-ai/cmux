#!/usr/bin/env python3
"""A pull request's red `cargo test` run, judged per test: a flake, the base's red, or the change's own.

cmux-tui-spec.yml's `acpmux tests` job runs acpmux's lib tests and hub_integration in the post-merge batch, and on a
pull request that touches acpmux when it carries full-ci or the repository variable ACPMUX_TESTS_ON_PULL_REQUESTS is
on (affected-jobs.json pull_request_skip, 2026-11-23). Before it, those suites ran only in Fast checks and the fleet, so #27921 and #27868 landed red tests
and base stayed red for hours (2026-10-30). When the head's run is red, the job runs each failing test again alone
on the head (the retry) and on the merge parent (the base), then asks this script:

    git diff --name-only BASE HEAD | cargo_test_verdict.py touches cmux-tui/crates/acpmux
        whether the change touches the crate's inputs: its directory, every path dependency's (followed through
        `workspace = true` to the workspace's table), the files they include_str!/include_bytes! from elsewhere,
        and the workspace manifest, lockfile, toolchain and this job's own files. Prints the touched paths and
        exits 0, or exits 1 when none is touched.
    cargo_test_verdict.py failed HEAD.log
        prints the head's failing test names, one per line, for the retry and the base replay.
    cargo_test_verdict.py judge --head HEAD.log [--retry RETRY.log] [--base BASE.log] [--job NAME]
                                [--recent-base PUSH.log --recent-base-label LABEL]
        prints GitHub annotations and exits 0 when no red is the change's own, 1 when one is. PUSH.log is the base
        branch's own last whole run of the job: a test red there is the base's, as one red on the merge parent is.

The verdict:
- A test that failed on the head and passed when run again alone is a flake: it warns (title `Known flake excused`),
  unless the merge base does not have it: a new test that flakes is the change's own red.
- The rest are judged by scripts/ci/test_reds.py, the one per-test classifier for "red on the base, so not ours":
  a test the base fails too warns as a base red; a test that passes or does not exist on the base, a crash
  (signal, abort) and a cut-short run (a test binary that printed no `test result:`) are the change's own red.
- A red run that names no failing test (a compile error) is the change's own red.
"""
from __future__ import annotations

import argparse
import bisect
import fnmatch
import hashlib
import http.client
import importlib.util
import json
import os
import platform
import posixpath
import re
import signal
import socket
import stat
import subprocess
import sys
import tomllib
from pathlib import Path
from typing import Collection, Mapping
try:
    import pwd
except ImportError:  # Windows
    pwd = None

# By name, never by path: one module object (and one Unreadable class) for a caller that also imports it, such as
# tests/test_base_red_excuse.py, which hands crate_inputs a GitTree of its own, and the tests that load test_reds.py
# (cmux tests/test_script_module_loads.py: a path load here made a second test_reds object).
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ci_process_tree import run_bounded  # noqa: E402
import git_tree  # noqa: E402
import test_reds  # noqa: E402

# Inputs of every crate in the cmux-tui workspace, and this job's own files.
WORKSPACE = "cmux-tui"
ALWAYS = (
    f"{WORKSPACE}/Cargo.toml", f"{WORKSPACE}/Cargo.lock", f"{WORKSPACE}/rust-toolchain.toml",
    f"{WORKSPACE}/rust-toolchain", f"{WORKSPACE}/.cargo/", ".github/workflows/cmux-tui-spec.yml",
    ".github/actions/setup-cmux-tui-rust/", ".github/actions/runner-cargo-home/",
    "scripts/ci/cargo_test_verdict.py", "scripts/ci/git_tree.py", "scripts/ci/test_reds.py",
    "tests/test_cargo_test_verdict.py",
)
# Files a crate's tests read at test time, not with include_str! (a path ending in / is a
# directory): acpmux's v2 gate registry tests read the nightly's gate script and its lines,
# and its v2 home test runs the script through its stand-in test.
READ_AT_TEST_TIME = {
    "cmux-tui/crates/acpmux": (
        "scripts/cmux-next/run-v2-gates.sh",
        "scripts/cmux-next/tests/run-v2-gates.test.sh",
        "scripts/cmux-next/v2-gates.d/",
    ),
}
# include!/include_str!/include_bytes! of a literal path, from the source's directory.
INCLUDE = re.compile(r'\binclude(?:_str|_bytes)?!\(\s*"([^"]+)"')
# #[path = "..."] on a module: compiled from that file (cmux#45420 review: cmux-cloud-client's build.rs compiles
# workers/cmux-vm/cli/crates/cmux-vm-codegen/src/normalize.rs this way).
PATH_ATTR = re.compile(r'#\[\s*path\s*=\s*"([^"]+)"\s*\]')
# include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../spec/x.json")) names a path from the crate directory;
# include_str!(concat!("../dir/", $name, ".json")) one from the source's directory. The first literal is the path, or,
# when more pieces follow it (a macro's $name), the directory it opens: its prefix up to the last "/" (cmux#45420
# review P3-F1: the Windows check skipped a change to cmux-tui/spec/browser-host-operations.json). env!("OUT_DIR") and
# other non-literal heads name no file of the tree and are not matched.
INCLUDE_CONCAT = re.compile(r'\binclude(?:_str|_bytes)?!\(\s*concat!\(\s*(env!\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*)?'
                            r'"([^"]*)"\s*([,)])')


def _concat_includes(tree, crate: str, source: str, text: str) -> list[str]:
    """The paths (files, or the directory a macro-built name opens) TEXT's include_str!(concat!(...)) calls name."""
    found = []
    for match in INCLUDE_CONCAT.finditer(text):
        manifest_dir, literal, after = match.groups()
        if after == ",":
            literal = literal[:literal.rfind("/") + 1] if "/" in literal else ""
        relative = literal.lstrip("/") if manifest_dir else literal
        if not relative.strip("/."):
            continue  # the crate or source directory itself: nothing narrower than what is already counted
        named = _follow(tree, crate if manifest_dir else posixpath.dirname(source), relative.rstrip("/"))
        if named is not None:
            found.append(named)
    return found
DEPENDENCY_TABLES = ("dependencies", "dev-dependencies", "build-dependencies")
PASSED = re.compile(r"^test (\S+) \.\.\. ok$")
FAILED_LINE = re.compile(r"^test (\S+) \.\.\. FAILED$")


def _enabled(manifest: dict, features=(), default: bool = True) -> tuple[set[str], dict[str, set[str]]]:
    """What MANIFEST's default features (when DEFAULT) and FEATURES turn on: the optional dependencies (`dep:x`, `x`,
    `x/feature`) and, per dependency, the features they ask of it (`x/feature`, `x?/feature`)."""
    table = manifest.get("features", {})
    enabled, asked = set(), {}
    queue, seen = (list(table.get("default", [])) if default else []) + list(features), set()
    while queue:
        item = queue.pop()
        if item in seen:
            continue
        seen.add(item)
        if item.startswith("dep:"):
            enabled.add(item[4:])
        elif "/" in item:
            name, feature = item.split("/", 1)
            if not name.endswith("?"):
                enabled.add(name)
            asked.setdefault(name.rstrip("?"), set()).add(feature)
        elif item in table:
            queue += table[item]
        else:
            enabled.add(item)
    return enabled, asked


def _default_optional(manifest: dict) -> set[str]:
    """The optional dependencies MANIFEST's default features turn on (`dep:x`, `x`, `x/feature`)."""
    return _enabled(manifest)[0]


def _dependency_edges(manifest: dict, crate: str, workspace: str, shared: dict, features=(),
                      default: bool = True, dev: bool = True) -> list[tuple[str, frozenset[str], bool]]:
    """(directory, features asked of it, its default features on) for each path dependency a build of the crate with
    FEATURES (plus its defaults when DEFAULT) builds: an optional one only when a turned-on feature turns it on
    (acpmux's `hub-carrier` pulls in cmux-remote only when a build asks for it); dev-dependencies only when DEV (the
    crate's own tests are built). Repository paths."""
    kinds = DEPENDENCY_TABLES if dev else tuple(k for k in DEPENDENCY_TABLES if k != "dev-dependencies")
    tables = [manifest.get(name, {}) for name in kinds]
    tables += [target.get(name, {}) for target in manifest.get("target", {}).values() for name in kinds]
    optional_on, asked = _enabled(manifest, features, default)
    found = []
    for table in tables:
        for name, spec in table.items():
            if not isinstance(spec, dict):
                continue
            if spec.get("optional") and name not in optional_on:
                continue
            inherited = shared.get(name, {}) if spec.get("workspace") else {}
            inherited = inherited if isinstance(inherited, dict) else {}
            wanted = frozenset(spec.get("features", [])) | frozenset(inherited.get("features", [])) \
                | frozenset(asked.get(name, ()))
            uses_default = spec.get("default-features", inherited.get("default-features", True)) is not False
            if "path" in spec:
                found.append((posixpath.normpath(posixpath.join(crate, spec["path"])), wanted, uses_default))
            elif spec.get("workspace") and "path" in inherited:
                found.append((posixpath.normpath(posixpath.join(workspace, inherited["path"])), wanted, uses_default))
    return found


def _path_dependencies(manifest: dict, crate: str, workspace: str, shared: dict) -> list[str]:
    """The path dependencies a plain `cargo test` of the crate builds (_dependency_edges' directories)."""
    return [path for path, _features, _default in _dependency_edges(manifest, crate, workspace, shared)]


def _outside(path: str) -> bool:
    """PATH (normalized, from the repository root) leaves the repository: `..` up, or absolute (`path = "/dep"`)."""
    return path == ".." or path.startswith("../") or path.startswith("/")


def _follow(tree, directory: str, relative: str) -> str | None:
    """DIRECTORY/RELATIVE in the tree with each symlink followed before a `..` (as the filesystem resolves it), or
    None when it leaves the repository."""
    if relative.startswith("/"):
        return None  # include_str!("/x") names the filesystem's /x, outside the repository
    try:
        return _walk(tree, directory, relative)
    except git_tree.NeedsFullTree:
        raise
    except git_tree.Unreadable:
        return None  # a symlink out of the tree or a loop: outside the repository, as resolve() left it


def _walk(tree, directory: str, relative: str) -> str | None:
    index = getattr(tree, "_tested_inputs_index", None)
    real = index.real if index is not None else tree.real
    at = directory
    for part in relative.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            at = real(at) if at else at
            if not at:
                return None
            at = posixpath.dirname(at)
        else:
            at = f"{at}/{part}" if at else part
    if _outside(at):
        return None
    return real(at)


# A "../" string literal in a crate's source: an include_str!/include_bytes! path, or a test's CARGO_MANIFEST_DIR
# join of a fixture outside the crate (scripts/ci/cargo_affected.py's RELATIVE_REF).
RELATIVE_REF = re.compile(r'"(/?(?:\.\./)+[A-Za-z0-9_.][^"\s{}]*)"')
_EMPTY_FS: frozenset[str] = frozenset()
# Chunk size for pipelining OIDs through tree._batch (512 * 41 = 20,992 B, safely below 64 KB pipe buffer).
_BATCH_CHUNK = 512


def _has_include_macro(data: bytes) -> bool:
    return b"include" in data and (
        b"include!(" in data or b"include_str!(" in data or b"include_bytes!(" in data
    )


class _BinaryBlob:
    pass


_BINARY_BLOB = _BinaryBlob()
# Content-addressed caches keyed by git blob OID, shared across GitTrees in the same process
# (e.g. affected_jobs.py route inspecting both base and head trees where >99% of blobs are identical).
# Only consulted after verifying the OID is not missing in the current tree (preserving NeedsFullTree).
# Value: (inc_rels, path_rels, rel_refs, concat_text_or_None) or _BINARY_BLOB
_SOURCE_OID_CACHE: dict[str, tuple[tuple[str, ...], tuple[str, ...], tuple[str, ...], str | None] | _BinaryBlob] = {}
_MANIFEST_OID_CACHE: dict[str, dict] = {}
_EMPTY_SOURCE_FACTS: tuple[tuple[str, ...], tuple[str, ...], tuple[str, ...], str | None] = ((), (), (), None)


def _extract_source_facts_from_bytes(
    data: bytes,
) -> tuple[tuple[str, ...], tuple[str, ...], tuple[str, ...], str | None] | _BinaryBlob:
    """Extract raw include/path/relative-ref literals from Rust source bytes in one pass.

    All trigger tokens ("include", "../", "#[path", "# [path") are pure 7-bit ASCII, so scanning raw
    bytes before UTF-8 decoding is 100% equivalent to scanning data.decode("utf-8", "replace") while
    skipping UTF-8 decoding and regexes on the ~70% of Rust files that contain none of them.
    """
    if b"\0" in data[:git_tree.BINARY_PROBE]:
        return _BINARY_BLOB
    has_inc = _has_include_macro(data)
    has_path = b"#[path" in data or b"# [path" in data
    has_rel = b"../" in data
    if not has_inc and not has_path and not has_rel:
        return _EMPTY_SOURCE_FACTS
    text = data.decode("utf-8", "replace")
    inc_rels = tuple(m.group(1) for m in INCLUDE.finditer(text)) if has_inc else ()
    concat_text = text if (has_inc and "concat!" in text) else None
    path_rels = tuple(m.group(1) for m in PATH_ATTR.finditer(text)) if has_path else ()
    rel_refs = tuple(RELATIVE_REF.findall(text)) if has_rel else ()
    if not inc_rels and not path_rels and not rel_refs and concat_text is None:
        return _EMPTY_SOURCE_FACTS
    return (inc_rels, path_rels, rel_refs, concat_text)


def _root_package_dirs(tree, manifest: dict) -> set[str]:
    """What the workspace root package (cmux-tui-source-watch) is built from: its targets' directories, never the
    whole workspace directory (scripts/ci/cargo_affected.py's load_members reads it the same way). It exists so
    cmux-build-identity's stamp notices new workspace files, and that stamp is the commit, which every change moves
    anyway: counting all of cmux-tui/ as its input would make every file there an input of every crate that reaches
    cmux-build-identity (cmux-remote, cmux-tui), and route nothing."""
    index = getattr(tree, "_tested_inputs_index", None)
    package = manifest.get("package", {})
    paths = [package.get("build"), manifest.get("lib", {}).get("path")]
    paths += [target.get("path") for kind in ("bin", "test", "bench", "example") for target in manifest.get(kind, [])]
    dirs = {posixpath.normpath(posixpath.join(WORKSPACE, posixpath.dirname(p))) for p in paths if isinstance(p, str)}
    if index is not None:
        dirs |= {f"{WORKSPACE}/{name}" for name in ("src", "tests", "benches", "examples")
                 if index.rust_under(f"{WORKSPACE}/{name}")}
        has_build_rs = index.is_file(f"{WORKSPACE}/build.rs")
    else:
        dirs |= {f"{WORKSPACE}/{name}" for name in ("src", "tests", "benches", "examples")
                 if tree.files(f"{WORKSPACE}/{name}", ".rs")}
        has_build_rs = tree.is_file(f"{WORKSPACE}/build.rs")
    if package.get("build") is None and has_build_rs:
        dirs.add(f"{WORKSPACE}/build.rs")
    return {d for d in dirs if d != WORKSPACE}


def crate_inputs(repo: Path, crate_dir: str, tree=None) -> tuple[list[str], list[str]]:
    """The directories of CRATE_DIR and of every crate it reaches by path dependency, and the files under none of
    them that their Rust sources include_str!/include_bytes!, all relative to REPO.

    Read from the commit's tree (git_tree.GitTree of REPO at HEAD, or TREE), never the working tree: a sparse
    checkout that leaves a crate's directory out still has the crate (tests/test_base_red_excuse.py's
    SparseTreeReads). So a local run reads committed files only, not uncommitted edits. Raises git_tree.Unreadable when the workspace manifest cannot be read, and its NeedsFullTree
    when a partial clone lacks a blob the answer needs."""
    if tree is None:
        with git_tree.GitTree(repo) as owned:
            return crate_inputs(repo, crate_dir, owned)
    index = _index(tree)
    shared = index.workspace_shared()
    seen: set[str] = set()
    frontier = [posixpath.normpath(crate_dir)]
    while frontier:
        batch_crates: list[str] = []
        batch_manifests: list[str] = []
        for raw_crate in frontier:
            if _outside(raw_crate):
                continue
            crate = index.real(raw_crate)  # a symlinked crate directory is its target, as Path.resolve gave
            if crate in seen or _outside(crate) or crate in batch_crates:
                continue
            batch_crates.append(crate)
            if crate not in index.manifests and crate not in index.manifest_errors and index.is_file(f"{crate}/Cargo.toml"):
                batch_manifests.append(f"{crate}/Cargo.toml")
        if batch_manifests:
            index.prefetch_blobs(batch_manifests)
        next_frontier: list[str] = []
        for crate in batch_crates:
            manifest = index.manifest(crate, wrap_toml_error=False)
            if manifest is None:
                continue
            seen.add(crate)
            next_frontier += _path_dependencies(manifest, crate, WORKSPACE, shared)
        frontier = next_frontier
    dirs = sorted(seen)
    uncached = [crate for crate in seen if crate not in index.crate_includes_cache]
    if uncached:
        index.prefetch_blobs(source for crate in uncached for source in index.rust_under(crate))
        for crate in uncached:
            crate_files: set[str] = set()
            for source in index.rust_under(crate):
                facts = index.source_facts(source)
                if facts is not None:
                    inc_rels = facts[0]
                    if not inc_rels:
                        continue
                    here = posixpath.dirname(source)
                    for rel in inc_rels:
                        included = _follow(tree, here, rel)
                        if included is not None:
                            crate_files.add(included)
                    continue
                text = index.read_source_for_include(source)
                if text is None:
                    continue
                here = posixpath.dirname(source)
                for match in INCLUDE.finditer(text):
                    included = _follow(tree, here, match.group(1))
                    if included is not None:
                        crate_files.add(included)
            index.crate_includes_cache[crate] = frozenset(crate_files)
    files: set[str] = set()
    for crate in seen:
        files |= index.crate_includes_cache[crate]
    dir_prefixes = tuple(f"{d}/" for d in dirs)
    return dirs, sorted(path for path in files if not path.startswith(dir_prefixes))


# A dependency's targets that a build of the crates depending on it never compiles.
UNBUILT_TARGET_DIRS = ("tests", "benches", "examples")


class _Index:
    """One tree's Rust files, directory children, parsed manifests and pipelined blob cache, read once however many
    crates ask (a router walks a hundred crates for each of several jobs)."""

    def __init__(self, tree):
        self.tree = tree
        entries = tree.entries()
        self.entries = entries
        self.children: dict[str, set[str]] = {}
        is_gt = isinstance(tree, git_tree.GitTree)
        symlinks: list[str] = []
        cargo_oids: set[str] = set()
        if is_gt:
            rust: list[str] = []
            for path, (mode, oid) in entries.items():
                parent, _, _name = path.rpartition("/")
                self.children.setdefault(parent, set()).add(path)
                if mode == git_tree.SYMLINK:
                    symlinks.append(path)
                    if path.endswith(".rs") and tree.is_file(path):
                        rust.append(path)
                elif mode in git_tree.REGULAR:
                    if path.endswith(".rs"):
                        rust.append(path)
                        cargo_oids.add(oid)
                    elif path == "Cargo.toml" or path.endswith("/Cargo.toml"):
                        cargo_oids.add(oid)
            rust.sort()
            self.rust = rust
        else:
            self.rust = tree.files("", ".rs")
            for path in entries:
                parent, _, _name = path.rpartition("/")
                self.children.setdefault(parent, set()).add(path)
        self.symlink_set = frozenset(symlinks)
        self.symlink_prefixes = tuple(f"{s}/" for s in symlinks)
        self._complete_dirs = (
            is_gt
            and tree._read_blob is None
            and all(p in entries and entries[p][0] == git_tree.DIRECTORY for p in self.children if p)
        )
        # All .rs and Cargo.toml OIDs in the tree: checked in ONE rev-list call instead of all ~90k repo blobs.
        self._cargo_oids = cargo_oids
        self._cargo_missing: set[str] | None = None
        self._shared: dict | None = None
        self.manifests: dict[str, dict | None] = {}
        self.manifest_errors: dict[str, tomllib.TOMLDecodeError] = {}
        self.root_package_dirs: set[str] | None = None
        self.real_cache: dict[str, str] = {}
        self.exists_cache: dict[str, bool] = {}
        self.raw_blobs: dict[str, bytes] = {}
        self.texts: dict[str, str] = {}
        # Memoized compile-time and run-time refs per (crate, source); compile-only scans never pay for RELATIVE_REF.
        self.compiled_named: dict[tuple[str, str], frozenset[str]] = {}
        self.runtime_named: dict[tuple[str, str], frozenset[str]] = {}
        self.named: dict[tuple[str, str], tuple[frozenset[str], frozenset[str]]] = {}
        self.crate_dep_cache: dict[str, tuple[frozenset[str], frozenset[str]]] = {}
        self.crate_root_cache: dict[str, tuple[frozenset[str], frozenset[str] | None]] = {}
        self.crate_includes_cache: dict[str, frozenset[str]] = {}

    def _no_symlink(self, path: str) -> bool:
        return not self.symlink_set or (path not in self.symlink_set and not path.startswith(self.symlink_prefixes))

    def real(self, path: str) -> str:
        if self._complete_dirs and path in self.entries and self._no_symlink(path):
            return path
        cached = self.real_cache.get(path)
        if cached is not None:
            return cached
        resolved = self.tree.real(path)
        self.real_cache[path] = resolved
        return resolved

    def exists(self, path: str) -> bool:
        if self._complete_dirs and path in self.entries and self._no_symlink(path):
            return True
        cached = self.exists_cache.get(path)
        if cached is not None:
            return cached
        found = self.tree.resolve(path) is not None
        self.exists_cache[path] = found
        return found

    def is_file(self, path: str) -> bool:
        if self._complete_dirs and self._no_symlink(path):
            entry = self.entries.get(path)
            if entry is not None:
                return entry[0] in git_tree.REGULAR
            if not self.symlink_set and path and not path.startswith("/") and not path.endswith("/") \
                    and "//" not in path and ".." not in path and path != "." and "/./" not in path \
                    and not path.startswith("./") and not path.endswith("/."):
                return False
        return self.tree.is_file(path)

    def _missing_cargo_oids(self) -> set[str]:
        """Missing OIDs among all .rs and Cargo.toml blobs in the tree, probed ONCE via GitTree
        (skipping rev-list on non-promisor clones and reusing proven-present OIDs across trees)."""
        tree = self.tree
        if tree._missing is not None:
            return tree._missing
        if self._cargo_missing is not None:
            return self._cargo_missing
        self._cargo_missing = tree.check_missing_oids(self._cargo_oids)
        return self._cargo_missing

    def _ensure_batch(self) -> subprocess.Popen:
        tree = self.tree
        if tree._batch is None:
            try:
                tree._batch = subprocess.Popen(
                    ["git", "-C", str(tree.root), "cat-file", "--batch"],
                    env=git_tree._env(), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL, start_new_session=True, bufsize=1 << 20,
                )
            except OSError as why:
                raise git_tree.Unreadable(f"git cat-file failed in {tree.root}: {why}") from None
        return tree._batch

    def _text_strict(self, path: str) -> str:
        """Read UTF-8 text of PATH using the batched blob cache when available (falling back to tree.text)."""
        if self._complete_dirs and self._no_symlink(path):
            entry = self.entries.get(path)
            if entry is not None and entry[0] in git_tree.REGULAR and entry[1] in self._cargo_oids:
                oid = entry[1]
                data = self.raw_blobs.get(oid)
                if data is None:
                    self.prefetch_blobs((path,))
                    data = self.raw_blobs.get(oid)
                if data is not None:
                    if b"\0" in data[:git_tree.BINARY_PROBE]:
                        raise git_tree.Unreadable(f"{self.tree.ref}: {path} is binary, not text")
                    try:
                        return data.decode("utf-8", "strict")
                    except UnicodeDecodeError as why:
                        raise git_tree.Unreadable(f"{self.tree.ref}: {path} is not UTF-8 text ({why})") from None
        return self.tree.text(path)

    def _manifest_oid(self, path: str) -> str | None:
        if self._complete_dirs and self._no_symlink(path):
            entry = self.entries.get(path)
            if entry is not None and entry[0] in git_tree.REGULAR and entry[1] in self._cargo_oids:
                return entry[1]
        return None

    def workspace_shared(self) -> dict:
        if self._shared is None:
            path = f"{WORKSPACE}/Cargo.toml"
            oid = self._manifest_oid(path)
            manifest = None
            if oid is not None:
                if oid in self._missing_cargo_oids():
                    raise self.tree._needs_full_tree(path, oid)
                manifest = _MANIFEST_OID_CACHE.get(oid)
            if manifest is None:
                manifest = tomllib.loads(self._text_strict(path))
                if oid is not None:
                    _MANIFEST_OID_CACHE[oid] = manifest
            self._shared = manifest.get("workspace", {}).get("dependencies", {})
        return self._shared

    def manifest(self, crate: str, *, wrap_toml_error: bool = True) -> dict | None:
        if crate in self.manifests:
            return self.manifests[crate]
        if crate in self.manifest_errors:
            why = self.manifest_errors[crate]
            if wrap_toml_error:
                raise ValueError(f"{crate}/Cargo.toml does not parse: {why}") from why
            raise why
        manifest_path = f"{crate}/Cargo.toml"
        if not self.is_file(manifest_path):
            self.manifests[crate] = None
            return None
        oid = self._manifest_oid(manifest_path)
        if oid is not None:
            if oid in self._missing_cargo_oids():
                raise self.tree._needs_full_tree(manifest_path, oid)
            cached = _MANIFEST_OID_CACHE.get(oid)
            if cached is not None:
                self.manifests[crate] = cached
                return cached
        try:
            parsed = tomllib.loads(self._text_strict(manifest_path))
        except tomllib.TOMLDecodeError as why:
            self.manifest_errors[crate] = why
            if wrap_toml_error:
                raise ValueError(f"{manifest_path} does not parse: {why}") from why
            raise
        if oid is not None:
            _MANIFEST_OID_CACHE[oid] = parsed
        self.manifests[crate] = parsed
        return parsed

    def rust_under(self, directory: str) -> list[str]:
        stripped = directory.rstrip("/")
        if not stripped or stripped == ".":
            return list(self.rust)
        prefix = stripped + "/"
        at = bisect.bisect_left(self.rust, prefix)
        found = []
        while at < len(self.rust) and self.rust[at].startswith(prefix):
            found.append(self.rust[at])
            at += 1
        return found

    def prefetch_blobs(self, paths) -> None:
        """Pipeline a batch of regular-file blobs through tree._batch in bounded chunks (zero extra processes,
        zero pipe deadlocks, 128x fewer pipe flushes than reading one blob at a time), skipping OIDs already
        parsed in process-wide content-addressed caches."""
        if not self._complete_dirs:
            return
        check_oids: dict[str, str] = {}
        oid_to_path: dict[str, str] = {}
        for path in paths:
            if path in self.texts or not self._no_symlink(path):
                continue
            entry = self.entries.get(path)
            if entry is None or entry[0] not in git_tree.REGULAR:
                continue
            oid = entry[1]
            if oid not in self._cargo_oids:
                continue
            if oid not in check_oids:
                check_oids[oid] = path
            if path.endswith(".rs"):
                if oid in _SOURCE_OID_CACHE:
                    continue
            elif oid in _MANIFEST_OID_CACHE:
                continue
            if oid not in self.raw_blobs and oid not in oid_to_path:
                oid_to_path[oid] = path
        if not check_oids:
            return
        missing = self._missing_cargo_oids()
        tree = self.tree
        if missing:
            for oid, path in check_oids.items():
                if oid in missing:
                    raise tree._needs_full_tree(path, oid)
        if not oid_to_path:
            return
        batch = self._ensure_batch()
        stdin = batch.stdin
        stdout = batch.stdout
        assert stdin is not None and stdout is not None
        oids = list(oid_to_path)
        raw_blobs = self.raw_blobs
        for start in range(0, len(oids), _BATCH_CHUNK):
            chunk = oids[start:start + _BATCH_CHUNK]
            try:
                stdin.write("".join(f"{oid}\n" for oid in chunk).encode())
                stdin.flush()
            except OSError as why:
                tree._batch = None
                batch.kill()
                batch.wait()
                stdout.close()
                raise git_tree.Unreadable(
                    f"git cat-file in {tree.root} ended reading {oid_to_path[chunk[0]]}: {why}"
                ) from None
            for oid in chunk:
                path = oid_to_path[oid]
                try:
                    header = stdout.readline().split()
                except OSError as why:
                    tree._batch = None
                    batch.kill()
                    batch.wait()
                    stdout.close()
                    raise git_tree.Unreadable(f"git cat-file in {tree.root} ended reading {path}: {why}") from None
                if not header:
                    tree._batch = None
                    batch.kill()
                    code = batch.wait()
                    stdout.close()
                    raise git_tree.Unreadable(f"git cat-file in {tree.root} ended reading {path} (exit {code})")
                if len(header) == 2 and header[1] == b"missing":
                    raise tree._needs_full_tree(path, oid)
                if len(header) != 3:
                    raise git_tree.Unreadable(
                        f"git cat-file answered {' '.join(h.decode(errors='replace') for h in header)!r} for {path}"
                    )
                size = int(header[2])
                data = stdout.read(size)
                stdout.read(1)
                if path.endswith(".rs"):
                    _SOURCE_OID_CACHE[oid] = _extract_source_facts_from_bytes(data)
                else:
                    raw_blobs[oid] = data

    def source_facts(
        self, source: str,
    ) -> tuple[tuple[str, ...], tuple[str, ...], tuple[str, ...], str | None] | None:
        """Return content-addressed source facts for regular `.rs` files in a complete GitTree, or None
        to fall back to the general tree.text() path."""
        if not (self._complete_dirs and self._no_symlink(source) and source.endswith(".rs")):
            return None
        entry = self.entries.get(source)
        if entry is None or entry[0] not in git_tree.REGULAR or entry[1] not in self._cargo_oids:
            return None
        oid = entry[1]
        missing = self._missing_cargo_oids()
        if oid in missing:
            raise self.tree._needs_full_tree(source, oid)
        facts = _SOURCE_OID_CACHE.get(oid)
        if facts is None:
            self.prefetch_blobs((source,))
            facts = _SOURCE_OID_CACHE.get(oid)
            if facts is None:
                return None
        if facts is _BINARY_BLOB:
            raise git_tree.Unreadable(f"{self.tree.ref}: {source} is binary, not text")
        return facts

    def _raw_bytes(self, source: str) -> bytes | None:
        if self._complete_dirs and self._no_symlink(source):
            entry = self.entries.get(source)
            if entry is not None and entry[0] in git_tree.REGULAR:
                return self.raw_blobs.get(entry[1])
        return None

    def read_source_for_include(self, source: str) -> str | None:
        text = self.texts.get(source)
        if text is not None:
            return text if ("include!(" in text or "include_str!(" in text or "include_bytes!(" in text) else None
        data = self._raw_bytes(source)
        if data is not None:
            if not data:
                return None
            if b"\0" in data[:git_tree.BINARY_PROBE]:
                raise git_tree.Unreadable(f"{self.tree.ref}: {source} is binary, not text")
            if not _has_include_macro(data):
                return None
            text = data.decode("utf-8", "replace")
            self.texts[source] = text
            return text
        text = self.tree.text(source, errors="replace")
        self.texts[source] = text
        return text if ("include!(" in text or "include_str!(" in text or "include_bytes!(" in text) else None

    def read_source_for_compile(self, source: str, is_build_rs: bool) -> str | None:
        text = self.texts.get(source)
        if text is not None:
            return text
        data = self._raw_bytes(source)
        if data is not None:
            if not data:
                return None
            if b"\0" in data[:git_tree.BINARY_PROBE]:
                raise git_tree.Unreadable(f"{self.tree.ref}: {source} is binary, not text")
            if not _has_include_macro(data) and b"#[path" not in data and b"# [path" not in data \
                    and not (is_build_rs and b"../" in data):
                return None
            text = data.decode("utf-8", "replace")
            self.texts[source] = text
            return text
        text = self.tree.text(source, errors="replace")
        self.texts[source] = text
        return text

    def read_source_for_runtime(self, source: str) -> str | None:
        text = self.texts.get(source)
        if text is not None:
            return text if "../" in text else None
        data = self._raw_bytes(source)
        if data is not None:
            if not data:
                return None
            if b"\0" in data[:git_tree.BINARY_PROBE]:
                raise git_tree.Unreadable(f"{self.tree.ref}: {source} is binary, not text")
            if b"../" not in data:
                return None
            text = data.decode("utf-8", "replace")
            self.texts[source] = text
            return text
        text = self.tree.text(source, errors="replace")
        self.texts[source] = text
        return text if "../" in text else None


def _index(tree) -> _Index:
    index = getattr(tree, "_tested_inputs_index", None)
    if index is None:
        index = _Index(tree)
        tree._tested_inputs_index = index
    return index


def _source_compiled(tree, index: "_Index", crate: str, source: str) -> frozenset[str]:
    """Files SOURCE (of CRATE) reads at compile time: include!/include_str!/include_bytes!, plain or through concat!,
    #[path] modules, and a build script's "../" literals. Memoized on INDEX without paying for RELATIVE_REF on
    ordinary dependency sources."""
    key = (crate, source)
    cached = index.compiled_named.get(key)
    if cached is not None:
        return cached
    is_build_rs = source == f"{crate}/build.rs"
    facts = index.source_facts(source)
    if facts is not None:
        if facts is _EMPTY_SOURCE_FACTS:
            index.compiled_named[key] = _EMPTY_FS
            return _EMPTY_FS
        inc_rels, path_rels, rel_refs, concat_text = facts
        if not inc_rels and not path_rels and concat_text is None and not (is_build_rs and rel_refs):
            index.compiled_named[key] = _EMPTY_FS
            return _EMPTY_FS
        here = posixpath.dirname(source)
        compiled: set[str] = set()
        for rel in inc_rels:
            included = _follow(tree, here, rel)
            if included is not None:
                compiled.add(included)
        if concat_text is not None:
            compiled.update(_concat_includes(tree, crate, source, concat_text))
        for rel in path_rels:
            named = _follow(tree, here, rel)
            if named is not None:
                compiled.add(named)
        if is_build_rs and rel_refs:
            compiled |= _source_runtime(tree, index, crate, source)
        result = frozenset(compiled) if compiled else _EMPTY_FS
        index.compiled_named[key] = result
        return result
    text = index.read_source_for_compile(source, is_build_rs)
    if text is None:
        index.compiled_named[key] = _EMPTY_FS
        return _EMPTY_FS
    here = posixpath.dirname(source)
    compiled = set()
    if "include" in text:  # most sources include nothing: skip the regexes, which dominate a route's time
        for match in INCLUDE.finditer(text):
            included = _follow(tree, here, match.group(1))
            if included is not None:
                compiled.add(included)
        if "concat!" in text:
            compiled.update(_concat_includes(tree, crate, source, text))
    if "#[path" in text or "# [path" in text:
        for match in PATH_ATTR.finditer(text):
            named = _follow(tree, here, match.group(1))
            if named is not None:
                compiled.add(named)
    if is_build_rs and "../" in text:
        compiled |= _source_runtime(tree, index, crate, source)
    result = frozenset(compiled) if compiled else _EMPTY_FS
    index.compiled_named[key] = result
    return result


def _source_runtime(tree, index: "_Index", crate: str, source: str) -> frozenset[str]:
    """The "../" paths SOURCE (of CRATE) reads at run time (or build time for build.rs). Memoized on INDEX."""
    key = (crate, source)
    cached = index.runtime_named.get(key)
    if cached is not None:
        return cached
    facts = index.source_facts(source)
    if facts is not None:
        rel_refs = facts[2]
        if not rel_refs:
            index.runtime_named[key] = _EMPTY_FS
            return _EMPTY_FS
        here = posixpath.dirname(source)
        at_run_time: set[str] = set()
        for literal in rel_refs:
            stripped = literal.lstrip("/")
            for anchor in (here, crate):
                named = _follow(tree, anchor, stripped)
                if named and not crate.startswith(f"{named}/") and index.exists(named):
                    at_run_time.add(named)
        result = frozenset(at_run_time) if at_run_time else _EMPTY_FS
        index.runtime_named[key] = result
        return result
    text = index.read_source_for_runtime(source)
    if text is None:
        index.runtime_named[key] = _EMPTY_FS
        return _EMPTY_FS
    here = posixpath.dirname(source)
    at_run_time = set()
    for literal in RELATIVE_REF.findall(text):
        for anchor in (here, crate):
            named = _follow(tree, anchor, literal.lstrip("/"))
            # An ancestor of the crate (cmux-tui/, cmux-tui/crates/) is a tree walk, not a fixture: counting it
            # would make the crate an input of every file beside it (cargo_affected.py skips them too).
            if named and not crate.startswith(f"{named}/") and index.exists(named):
                at_run_time.add(named)
    result = frozenset(at_run_time) if at_run_time else _EMPTY_FS
    index.runtime_named[key] = result
    return result


def _source_names(tree, index: "_Index", crate: str, source: str) -> tuple[frozenset[str], frozenset[str]]:
    """What SOURCE (of CRATE) names: (compile-time reads, run-time "../" reads). Memoized on INDEX."""
    key = (crate, source)
    cached = index.named.get(key)
    if cached is not None:
        return cached
    result = (_source_compiled(tree, index, crate, source), _source_runtime(tree, index, crate, source))
    index.named[key] = result
    return result


def tested_crate_inputs(tree, crate_dir: str, features=(), references: bool = True, binaries: bool = False) -> list[str]:
    """Every path whose change can change a `cargo test -p CRATE` (FEATURES: its `--features`) at TREE's commit, as
    paths and directories of the repository; scripts/ci/affected_jobs.py routes pull-request jobs by them. What cargo
    builds, and so what is read, as precisely as the manifests say and never less:

    - CRATE_DIR, all of it, and the files its sources name outside it: include_str!/include_bytes!, and any "../"
      literal naming an existing path (a test's CARGO_MANIFEST_DIR join of a fixture), unless not REFERENCES (a
      job that only compiles reads no fixture at run time);
    - every crate it reaches by path dependency: its normal and build dependencies with the features each edge asks
      for (`features = [...]`, `x/feature`, `default-features = false`), unified per crate as cargo does, so an
      optional dependency a feature turns on counts; dev-dependencies only of CRATE_DIR itself (cargo builds no
      other crate's tests). Of those crates, everything but their own tests/, benches/ and examples/, and the
      files their include_str!/include_bytes! name;
    - the workspace root package (cmux-tui-source-watch, a build dependency of cmux-build-identity) as its targets
      only (_root_package_dirs), never all of cmux-tui/.

    BINARIES: the job uses only the crate's built library and binaries (cmux-next.yml's daemon-test runs the published
    binaries): CRATE_DIR is read like a dependency (no tests/, benches/, examples/, dev-dependencies or fixtures).

    Raises git_tree.Unreadable as crate_inputs does."""
    index = _index(tree)
    shared = index.workspace_shared()
    root = index.real(posixpath.normpath(crate_dir))
    # crate directory -> (features, default features on): grown until no edge adds one.
    built: dict[str, tuple[frozenset[str], bool]] = {}
    frontier = [(root, frozenset(features), True)]
    while frontier:
        # Resolve frontier and pipeline any unread Cargo.toml manifests through tree._batch.
        resolved_frontier: list[tuple[str, frozenset[str], bool]] = []
        batch_manifests: list[str] = []
        seen_manifests: set[str] = set()
        for raw_crate, wanted, uses_default in frontier:
            if _outside(raw_crate):
                continue
            crate = index.real(raw_crate)  # a symlinked crate directory is its target, as Path.resolve gave
            if _outside(crate):
                continue
            resolved_frontier.append((crate, wanted, uses_default))
            if crate not in index.manifests and crate not in index.manifest_errors and crate not in seen_manifests:
                seen_manifests.add(crate)
                if index.is_file(f"{crate}/Cargo.toml"):
                    batch_manifests.append(f"{crate}/Cargo.toml")
        if batch_manifests:
            index.prefetch_blobs(batch_manifests)
        next_frontier: list[tuple[str, frozenset[str], bool]] = []
        for crate, wanted, uses_default in resolved_frontier:
            manifest = index.manifest(crate, wrap_toml_error=True)
            if manifest is None:
                continue
            had, had_default = built.get(crate, (None, False))
            now = (wanted | (had or frozenset()), uses_default or had_default)
            if had is not None and now == (had, had_default):
                continue
            built[crate] = now
            next_frontier += _dependency_edges(manifest, crate, WORKSPACE, shared, *now, dev=crate == root and not binaries)
        frontier = next_frontier
    if root not in built:
        raise git_tree.Unreadable(f"{tree.ref}: {crate_dir} has no Cargo.toml")
    # Pipeline all needed .rs blobs for crates not yet aggregated on INDEX through tree._batch.
    prefetch: list[str] = []
    for crate in built:
        if crate == WORKSPACE:
            if index.root_package_dirs is None:
                index.root_package_dirs = _root_package_dirs(tree, index.manifests[crate])
            for d in index.root_package_dirs:
                prefetch.extend(index.rust_under(d))
        elif crate == root and not binaries:
            cached_root = index.crate_root_cache.get(crate)
            if cached_root is None or (references and cached_root[1] is None):
                prefetch.extend(index.rust_under(crate))
        elif crate not in index.crate_dep_cache:
            prefix = f"{crate}/"
            plen = len(prefix)
            prefetch.extend(
                s for s in index.rust_under(crate) if s[plen:].split("/", 1)[0] not in UNBUILT_TARGET_DIRS
            )
    if prefetch:
        index.prefetch_blobs(prefetch)
    inputs: set[str] = set()
    for crate in built:
        if crate == WORKSPACE:
            owned = sorted(index.root_package_dirs)
            inputs |= set(owned)
            want_refs = references and crate == root
            for d in owned:
                for source in index.rust_under(d):
                    inputs |= _source_compiled(tree, index, crate, source)
                    if want_refs:
                        inputs |= _source_runtime(tree, index, crate, source)
            continue
        if crate == root and not binaries:
            inputs.add(crate)
            cached_root = index.crate_root_cache.get(crate)
            if cached_root is None:
                all_compiled: set[str] = set()
                all_refs: set[str] | None = set() if references else None
                for source in index.rust_under(crate):
                    all_compiled |= _source_compiled(tree, index, crate, source)
                    if all_refs is not None:
                        all_refs |= _source_runtime(tree, index, crate, source)
                cached_root = (frozenset(all_compiled), frozenset(all_refs) if all_refs is not None else None)
                index.crate_root_cache[crate] = cached_root
            elif references and cached_root[1] is None:
                all_refs_set: set[str] = set()
                for source in index.rust_under(crate):
                    all_refs_set |= _source_runtime(tree, index, crate, source)
                cached_root = (cached_root[0], frozenset(all_refs_set))
                index.crate_root_cache[crate] = cached_root
            inputs |= cached_root[0]
            if references and cached_root[1]:
                inputs |= cached_root[1]
            continue
        cached_dep = index.crate_dep_cache.get(crate)
        if cached_dep is None:
            prefix = f"{crate}/"
            plen = len(prefix)
            children = frozenset(
                path for path in index.children.get(crate, ()) if path[plen:] not in UNBUILT_TARGET_DIRS
            )
            dep_compiled: set[str] = set()
            for source in index.rust_under(crate):
                if source[plen:].split("/", 1)[0] not in UNBUILT_TARGET_DIRS:
                    dep_compiled |= _source_compiled(tree, index, crate, source)
            cached_dep = (children, frozenset(dep_compiled))
            index.crate_dep_cache[crate] = cached_dep
        inputs |= cached_dep[0]
        inputs |= cached_dep[1]
    return sorted(inputs)


def touches(repo: Path, crate_dir: str, changed: list[str]) -> list[str]:
    """The changed paths that are inputs of CRATE_DIR's tests."""
    dirs, files = crate_inputs(repo, crate_dir)
    always = ALWAYS + READ_AT_TEST_TIME.get(crate_dir, ())
    prefixes = tuple(f"{d}/" for d in dirs) + tuple(p for p in always if p.endswith("/"))
    exact = set(files) | {p for p in always if not p.endswith("/")}
    return [path for path in changed if path in exact or path.startswith(prefixes)]


def read_text(path: Path | None) -> str | None:
    """The log at PATH, its colour codes stripped here, once, so no parser of it sees raw colour (#41329's review F2)."""
    if path is None or not path.exists():
        return None
    return test_reds.plain(path.read_text(errors="replace"))


def failed_names(log: str) -> list[str]:
    return sorted(test_reds.read(log).failed)


def passed_names(log: str | None) -> set[str]:
    if not log:
        return set()
    return {m.group(1) for line in test_reds.lines_of(log) for m in [PASSED.match(line)] if m}


# A binary's closing line, its counts rewritten when its flakes are taken out (without_failures).
RESULT_COUNTS = re.compile(r"test result: FAILED\. (\d+) passed; (\d+) failed;")


def without_failures(log: str, names: set[str]) -> str:
    """The head's log with the FAILED lines of NAMES taken out: its crashes and cut-short binaries still count. Each
    binary's `test result:` line counts them as passed, so its total still matches the failures it names: test_reds
    reads a total above its names as a failure no parser names (cmux#41244), which a flake that passed alone is not.
    Every line is matched as test_reds reads it (log_lines: no stamp, no colour), and a rewritten summary is written
    in that form: matched on the raw line, colour around FAILED kept the count while its name went (#41329's review
    F2)."""
    raw = log.splitlines()
    texts = test_reds.log_lines(log)  # one per raw line
    skip = test_reds.echoed(texts)
    kept, taken = [], 0
    parents: list[int] = []
    for n, (line, text) in enumerate(zip(raw, texts)):
        if n in skip:
            kept.append(line)
            continue
        # Keep removed flakes in their own binary, including a child run printed in captured stdout.
        if test_reds.CARGO_RUNNING.match(text):
            parents.append(taken)
            taken = 0
        if (match := FAILED_LINE.match(text)) and match.group(1) in names:
            taken += 1
            continue
        if text.startswith("test result: "):
            if taken and (counts := RESULT_COUNTS.search(text)):
                passed, failed = int(counts.group(1)) + taken, max(int(counts.group(2)) - taken, 0)
                state = "FAILED" if failed else "ok"
                line = RESULT_COUNTS.sub(f"test result: {state}. {passed} passed; {failed} failed;", text, count=1)
            taken = parents.pop() if parents else 0
        kept.append(line)
    return "\n".join(kept)


def judge(head: str | None, retry: str | None, base: str | None, job: str, recent: str | None = None,
          recent_label: str = "the base branch's last run") -> tuple[bool, list[str]]:
    """(own, annotations): own is True when a red is the change's own. RECENT: the base branch's own last run of the
    job (a feat-cmux-next push's whole log); a test red there is the base's as one red on the merge parent is
    (test_reds.classify_any), so the job need not rebuild the merge parent to replay it."""
    if head is None or not head.strip():
        return True, [f"::error title={job}::the head's test log is missing or empty, so no test can be judged"]
    found = test_reds.read(head)
    flaky = found.failed & passed_names(retry)
    # A test the merge base does not have is new in this change, and a new test that flakes is the change's to fix
    # before it lands: no excuse for it, however its retry went. Only a base replay that ran (a `test result:` line)
    # says a test is missing; with no base log, or one that never ran, a pass alone still excuses as before.
    new = set()
    if base and any(line.startswith("test result: ") for line in test_reds.log_lines(base)):
        on_base = test_reds.read(base)
        new = flaky - passed_names(base) - on_base.failed
        flaky -= new
    # One title for every excused flake, on every workflow that excuses one: HQ's tap_flakes counts these annotations
    # on pull request runs as the reruns the excuse saved (reruns avoided per week on NOW).
    notes = [f"::warning title=Known flake excused::{name} ({job}) failed, then passed run again alone"
             for name in sorted(flaky)]
    notes += [f"::error title={job} (new flaky test)::{name} failed, then passed run again alone, and the merge base "
              "does not have it: a test this change adds must pass every run" for name in sorted(new)]
    if not found.failed and not found.crashes and not found.truncated:
        return True, notes + [f"::error title={job}::cargo test failed and named no failing test (a compile error?); "
                              "see the step's log"]
    bases = [(label, log) for label, log in (("the merge base", base), (recent_label, recent)) if log is not None]
    verdict = (test_reds.classify_any(without_failures(head, flaky), bases, job) if len(bases) > 1 or recent
               else test_reds.classify(without_failures(head, flaky), base, job, "the merge base"))
    if verdict is None:
        # Every failing test was a flake.
        return bool(new), notes
    if verdict.own:
        return True, notes + [f"::error title={job}::{reason}" for reason in verdict.reasons]
    where = "the merge base" if not recent else "the base"
    return False, notes + [f"::warning title={job} (base red)::{name} fails on {where} too"
                           for name in verdict.shared]


_PRISM_RUST_PARITY_SCOPE = "ci-rust-parity"
_PRISM_RUST_PARITY_SCHEMA = "cmux-rust-parity-pass/v1"
_PRISM_RUST_PARITY_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_BODY_BYTES = 16384
_PRISM_MAX_VERDICT_BYTES = 4096
_PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")
_PRISM_PARITY_INPUTS: dict[str, tuple[str, ...]] = {
    "clippy-changed": (
        "cmux-tui",
        "ghostty-next",
        ".cargo/config.toml",
        "scripts/cmux-next/rust_panic_ratchet.py",
        "scripts/cmux-next/rust-panic-baseline.json",
        "plans/cmux-next/rust-panic-free.md",
        ".github/scripts/cmux-tui-clippy-changed.py",
        ".github/scripts/cmux-tui-fmt-changed.py",
        ".github/scripts/test_cmux_tui_clippy_changed.py",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "compile-rust": (
        "cmux-tui",
        "workers/cmux-vm",
        "ghostty-next",
        ".cargo/config.toml",
        ".github/scripts/cmux-tui-clippy-changed.py",
        ".github/scripts/cmux-tui-fmt-changed.py",
        ".github/scripts/test_cmux_tui_clippy_changed.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "head-check": (
        "cmux-tui",
        "ghostty-next",
        ".cargo/config.toml",
        ".go-version",
        "go.mod",
        "scripts/cmux-next/cargo-locks.py",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "member-tests": (
        "cmux-tui",
        "ghostty-next",
        ".cargo/config.toml",
        "scripts/ci/cmux-next-member-tests.sh",
        "scripts/ci/cmux-next-daemon-test-packages.sh",
        "scripts/ci/cmux-tui-test-target.sh",
        "scripts/ci/acpmux-test-shards.py",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/cmux-next/run-v2-gates.sh",
        "scripts/cmux-next/tests/run-v2-gates.test.sh",
        "scripts/cmux-next/v2-gates.d",
    ),
    "daemon-tests": (
        "cmux-tui",
        "ghostty-next",
        ".cargo/config.toml",
        "scripts/ci/cmux-next-daemon-tests.sh",
        "scripts/ci/cmux-next-daemon-test-packages.sh",
        "scripts/ci/acpmux-test-shards.py",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/cmux-next/run-v2-gates.sh",
        "scripts/cmux-next/tests/run-v2-gates.test.sh",
        "scripts/cmux-next/v2-gates.d",
    ),
    "host-identity": (
        "cmux-tui/crates/cmux-host",
        "cmux-tui/Cargo.toml",
        "cmux-tui/Cargo.lock",
        ".cargo/config.toml",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "sdk-rust": (
        "cmux-tui/crates/cmux-sdk",
        "cmux-tui/crates/cmux-sidebar",
        "cmux-tui/Cargo.toml",
        "cmux-tui/Cargo.lock",
        "cmux-tui/rust-toolchain.toml",
        ".cargo/config.toml",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "sdk-msrv": (
        "cmux-tui/bindings",
        ".cargo/config.toml",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "rust-workspace": (
        ".cargo/config.toml",
        "cmux-tui/rust-toolchain.toml",
        ".github/rust-workspaces.toml",
        ".github/scripts/rust-workspaces.py",
        "ghostty-next",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "web": (
        "web",
        "webviews/package.json",
        "scripts/webviews_bun_version.py",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "cef-shim-cpp": (
        "Packages/macOS/CmuxNext/CEFShim",
        "scripts/cmux-next",
        "schemas",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "notices": (
        "scripts/cmux-next/generate-third-party-notices.sh",
        "scripts/cmux-next/notices",
        "scripts/cmux-next/lib/origin-net.sh",
        "scripts/cmux-next/lib/rbh-source.sh",
        "cmux-tui/build-support/notices",
        "Resources/ghostty/themes",
        "cmux-tui/rust-toolchain.toml",
        ".cargo/config.toml",
        "ghostty-next",
        "ghostty",
        "THIRD_PARTY_LICENSES.md",
        "REVIEW.md",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/feat-parity-check.sh",
    ),
    "rust-check": (
        "cmux-tui",
        "Native/OptChat/optchat-chief",
        "ghostty-next",
        ".cargo/config.toml",
        ".go-version",
        "go.mod",
        "scripts/cmux-next/rust_panic_ratchet.py",
        "scripts/cmux-next/rust-panic-baseline.json",
        "plans/cmux-next/rust-panic-free.md",
        "scripts/ci/cmux-tui-rust-check.sh",
        "scripts/ci/cmux-tui-fmt.sh",
        "scripts/ci/cmux-tui-base-red.tsv",
        "scripts/ci/cargo_test_verdict.py",
    ),
    "focused-test": (
        "cmux-tui",
        "ghostty-next",
        ".cargo/config.toml",
        "scripts/ci/cmux-tui-focused-test.sh",
        "scripts/ci/cmux-tui-test-packages.py",
        "scripts/ci/hung_test_watchdog.py",
        "scripts/ci/cargo_test_verdict.py",
    ),
    "selected-test": (
        "cmux-tui/Cargo.toml",
        "cmux-tui/Cargo.lock",
        "cmux-tui/rust-toolchain.toml",
        "cmux-tui/rust-toolchain",
        "cmux-tui/.cargo",
        ".cargo/config.toml",
        "ghostty-next",
        "scripts/ci/cargo-test-selected.sh",
        "scripts/ci/cargo-test-wine.sh",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/git_tree.py",
        "scripts/ci/test_reds.py",
    ),
    "lib-tests-pkg": (
        "cmux-tui/Cargo.toml",
        "cmux-tui/Cargo.lock",
        "cmux-tui/rust-toolchain.toml",
        "cmux-tui/rust-toolchain",
        "cmux-tui/.cargo",
        ".cargo/config.toml",
        "ghostty-next",
        "scripts/ci/cargo-lib-tests-at-once.sh",
        "scripts/ci/cargo_test_verdict.py",
        "scripts/ci/git_tree.py",
        "scripts/ci/test_reds.py",
    ),
}
# Per-mode overlay script closures under `_PRISM_OVERLAY_ROOTS` so unrelated `cmux-infra`
# overlay churn (bumps to `CI_INFRA_SHA` touching unrelated scripts/tests) does not
# wipe Rust parity prismd L1 Action Cache keys across modes. Unknown modes fail safe to
# hashing every overlaid file under `_PRISM_OVERLAY_ROOTS`.
_PRISM_MODE_OVERLAY_COMMON = (
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/ci_process_tree.py",
    "scripts/ci/crate_results.py",
    "scripts/ci/git_tree.py",
    "scripts/ci/test_reds.py",
    "scripts/ci/cargo-mem-env.sh",
    "scripts/ci/cargo-mem-jobs.sh",
    "scripts/ci/init-submodule.sh",
    "scripts/ci/install-zig-ci.sh",
    "scripts/ci/zig-tarballs.sha256",
    "scripts/ci/fleet-rust-cache.sh",
    "scripts/ci/hashlib.sh",
)
_PRISM_MODE_OVERLAY_EXTRA: dict[str, tuple[str, ...]] = {
    "clippy-changed": ("scripts/ci/clippy-base-seed.sh",),
    "compile-rust": ("scripts/ci/clippy-base-seed.sh", "scripts/ci/head_compile.py"),
    "head-check": ("scripts/ci/head_compile.py",),
    "member-tests": (
        "scripts/ci/install-nextest.sh",
        "scripts/ci/acpmux-build-features.sh",
        "scripts/ci/rust-targets.sh",
    ),
    "daemon-tests": (
        "scripts/ci/install-nextest.sh",
        "scripts/ci/acpmux-build-features.sh",
        "scripts/ci/rust-targets.sh",
        "scripts/ci/cmux-tui-rust-check.sh",
    ),
    "rust-check": (
        "scripts/ci/acpmux-build-features.sh",
        "scripts/ci/cargo_affected.py",
        "scripts/ci/cmux_tui_tree_key.py",
        "scripts/ci/install-nextest.sh",
        "scripts/ci/rust-targets.sh",
        "scripts/ci/tailnet-go.sh",
        "scripts/ci/acpmux-test-shards.py",
        "scripts/ci/cmux-next-daemon-test-packages.sh",
        "scripts/ci/cmux-next-daemon-tests.sh",
    ),
    "focused-test": (
        "scripts/ci/cmux-tui-focused-test.sh",
        "scripts/ci/cmux-tui-test-packages.py",
        "scripts/ci/hung_test_watchdog.py",
    ),
    "selected-test": (
        "scripts/ci/cargo-test-selected.sh",
        "scripts/ci/cargo-test-wine.sh",
    ),
    "lib-tests-pkg": (
        "scripts/ci/cargo-lib-tests-at-once.sh",
    ),
    "notices": ("scripts/ci/r2-cache.sh",),
    "web": ("scripts/ci/ensure-web-bundles.sh", "scripts/ci/r2-cache.sh"),
}


def _prism_mode_overlay_paths(mode: str) -> frozenset[str] | None:
    inputs = _PRISM_PARITY_INPUTS.get(mode)
    if not inputs:
        return None
    scoped = [p for p in inputs if _prism_is_overlay_rel(p)]
    scoped.extend(_PRISM_MODE_OVERLAY_COMMON)
    scoped.extend(_PRISM_MODE_OVERLAY_EXTRA.get(mode, ()))
    return frozenset(scoped)


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._sock_path)
        self.sock = sock


def _prism_is_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if (e.get("CMUX_RUST_PARITY_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_FEAT_PARITY_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_SELECTED_TEST_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_LIB_TESTS_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = _PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_s)
    try:
        sock.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            sock.close()
        except OSError:
            pass


def _prism_resolve_socket(env: Mapping[str, str] | None = None) -> str:
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "" as explicit disable.
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates: list[str] = []
    cmux_sock = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if cmux_sock:
        candidates.append(cmux_sock)
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = (e.get("HOME") or "").strip()
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append(_PRISM_DEFAULT_SOCKET)
    xdg_runtime = (e.get("XDG_RUNTIME_DIR") or "").strip()
    if xdg_runtime:
        candidates.append(os.path.join(xdg_runtime, "cmux-prismd", "prismd.sock"))
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if _prism_probe_socket(cand):
            return cand
    return ""


def _prism_is_overlay_rel(rel: str) -> bool:
    norm = rel.rstrip("/")
    for root in _PRISM_OVERLAY_ROOTS:
        if norm == root or norm.startswith(root + "/"):
            return True
    return False


def _prism_is_pycache_rel(rel: str) -> bool:
    parts = rel.rstrip("/").split("/")
    return "__pycache__" in parts or parts[-1].endswith((".pyc", ".pyo"))


def _prism_repo_overlay_digest(
    repo: Path,
    *,
    relevant_paths: Collection[str] | None = None,
) -> str | None:
    """Return '' when clean (or when only unrelated overlay files are dirty under `relevant_paths`),
    a sha256 digest when only ci-stable overlay roots (`scripts/ci`, `tests`) are modified/untracked/deleted
    (regular files only, no symlinks), or None on any other dirty path/symlink/error."""
    if not (repo / ".git").exists():
        return None
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    if not proc.stdout:
        return ""
    records: dict[str, str] = {}
    tokens = proc.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2:3] != b" ":
            return None
        code = rec[:2].decode("ascii", "replace")
        rel = os.fsdecode(rec[3:])
        if not _prism_is_overlay_rel(rel):
            return None
        if code == "??" and _prism_is_pycache_rel(rel):
            continue
        records[rel] = code
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return None
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not _prism_is_overlay_rel(orig):
                return None
            records.setdefault(orig, code)
    if not records:
        return ""
    try:
        repo_real = os.path.realpath(str(repo))
    except OSError:
        return None
    relevant_set = None if relevant_paths is None else frozenset(relevant_paths)
    verified_parents: set[str] = set()
    hashed_any = False
    h = hashlib.sha256()
    for rel in sorted(records):
        code = records[rel]
        parent_rel = os.path.dirname(rel)
        if parent_rel not in verified_parents:
            parent_path = os.path.join(str(repo), parent_rel) if parent_rel else str(repo)
            expected_parent = os.path.join(repo_real, parent_rel) if parent_rel else repo_real
            try:
                if os.path.realpath(parent_path) != expected_parent:
                    return None
            except OSError:
                return None
            verified_parents.add(parent_rel)
        full = repo / rel
        in_scope = relevant_set is None or rel in relevant_set
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            if in_scope:
                hashed_any = True
                h.update(rel.encode("utf-8") + b"\0" + code.encode("ascii") + b"\0deleted\n")
            continue
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        if not in_scope:
            continue
        try:
            file_dig = hashlib.sha256(full.read_bytes()).hexdigest()
        except OSError:
            return None
        mode_str = f"{stat.S_IMODE(st.st_mode):04o}"
        hashed_any = True
        h.update(
            rel.encode("utf-8")
            + b"\0"
            + code.encode("ascii")
            + b"\0"
            + mode_str.encode("ascii")
            + b"\0"
            + file_dig.encode("ascii")
            + b"\n"
        )
    return h.hexdigest() if hashed_any else ""


def _prism_write_allowed(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_RUST_PARITY_PRISM_WRITE") or "1").strip().lower() in ("0", "false", "off", "no"):
        return False
    if e.get("GITHUB_ACTIONS") == "true" and (e.get("GITHUB_EVENT_NAME") or "").startswith("pull_request"):
        event_path = (e.get("GITHUB_EVENT_PATH") or "").strip()
        repo = (e.get("GITHUB_REPOSITORY") or "").strip()
        if not event_path or not repo:
            return False
        try:
            event = json.loads(Path(event_path).read_text(encoding="utf-8"))
            head_repo = event["pull_request"]["head"]["repo"]["full_name"]
        except (OSError, ValueError, KeyError, TypeError):
            return False
        if head_repo != repo:
            return False
    return True


def _prism_resolve_git_specs(repo: Path, specs: list[str]) -> list[str] | None:
    """Resolve git object specs via one `git cat-file --batch-check` call."""
    if not specs:
        return []
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "cat-file", "--batch-check=%(objecttype) %(objectname)"],
            input="\n".join(specs) + "\n",
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    lines = proc.stdout.splitlines()
    if len(lines) != len(specs):
        return None
    out: list[str] = []
    for line in lines:
        if line.endswith(" missing"):
            out.append("missing")
        else:
            parts = line.split()
            if len(parts) < 2:
                return None
            out.append(f"{parts[0]}:{parts[1]}")
    return out


def _prism_cargo_manifests_digest(repo: Path, ref: str) -> str | None:
    """Digest every tracked Cargo.toml / Cargo.lock in REF (for head-check's whole-repo cargo-locks.py)."""
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "ls-tree", "-r", "-z", ref],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    entries: list[tuple[str, str]] = []
    cargo_suffixes = (b"/Cargo.toml", b"\tCargo.toml", b"/Cargo.lock", b"\tCargo.lock")
    for item in proc.stdout.split(b"\0"):
        if not item or not item.endswith(cargo_suffixes):
            continue
        sep = item.find(b"\t")
        if sep < 0:
            continue
        meta = item[:sep].decode("ascii", "replace").split()
        if len(meta) < 3:
            continue
        rel = os.fsdecode(item[sep + 1 :])
        entries.append((rel, f"{meta[0]}:{meta[1]}:{meta[2]}"))
    entries.sort()
    h = hashlib.sha256()
    for rel, sig in entries:
        h.update(rel.encode("utf-8") + b"\0" + sig.encode("ascii") + b"\n")
    return h.hexdigest()


_PRISM_TOML_PATH_DEP_RE = re.compile(r"""(?:^|[,{\s])path\s*=\s*["']([^"']+)["']""")


def _prism_batch_read_blobs(repo: Path, oids: list[str]) -> list[bytes] | None:
    """Fetch multiple git blob objects by OID in one `git cat-file --batch` subprocess."""
    if not oids:
        return []
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "cat-file", "--batch"],
            input=("\n".join(oids) + "\n").encode("ascii"),
            capture_output=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    raw = proc.stdout
    pos = 0
    total = len(raw)
    blobs: list[bytes] = []
    for _ in oids:
        nl = raw.find(b"\n", pos)
        if nl == -1:
            return None
        header = raw[pos:nl]
        pos = nl + 1
        if header.endswith(b" missing") or header.endswith(b" ambiguous"):
            return None
        parts = header.split()
        if len(parts) != 3 or parts[1] != b"blob":
            return None
        try:
            size = int(parts[2])
        except ValueError:
            return None
        if size < 0 or pos + size > total:
            return None
        blobs.append(raw[pos : pos + size])
        pos += size
        if pos < total and raw[pos : pos + 1] == b"\n":
            pos += 1
    return blobs


def _prism_workspace_closure(repo: Path, workspace_root: str) -> list[str] | None:
    """Resolve WORKSPACE_ROOT plus any transitive local path-dependency directories at HEAD."""
    norm = posixpath.normpath(workspace_root.strip().rstrip("/"))
    if not norm or norm in (".", "..") or norm.startswith("/") or norm.startswith("../"):
        return None
    seen_dirs: set[str] = set()
    frontier: list[str] = [norm]
    cargo_suffixes = (b"/Cargo.toml", b"\tCargo.toml")
    while frontier:
        cur_dir = frontier.pop()
        if cur_dir in seen_dirs:
            continue
        seen_dirs.add(cur_dir)
        try:
            ls_proc = run_bounded(
                ["git", "-C", str(repo), "ls-tree", "-r", "-z", "HEAD", "--", cur_dir],
                capture_output=True,
                timeout=10,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            return None
        if ls_proc.returncode != 0:
            return None
        manifests: list[tuple[str, str]] = []
        for rec in ls_proc.stdout.split(b"\0"):
            if not rec or not rec.endswith(cargo_suffixes):
                continue
            tab = rec.find(b"\t")
            if tab < 0:
                continue
            meta = rec[:tab].decode("ascii", "replace").split()
            if len(meta) < 3 or meta[1] != "blob":
                continue
            rel = os.fsdecode(rec[tab + 1 :])
            manifests.append((rel, meta[2]))
        if not manifests:
            continue
        blobs = _prism_batch_read_blobs(repo, [oid for _, oid in manifests])
        if blobs is None:
            return None
        for (mrel, _oid), raw_blob in zip(manifests, blobs):
            mdir = posixpath.dirname(mrel)
            text = raw_blob.decode("utf-8", errors="replace")
            for match in _PRISM_TOML_PATH_DEP_RE.finditer(text):
                dep_raw = match.group(1).strip()
                if not dep_raw:
                    continue
                if dep_raw.startswith("/"):
                    return None
                resolved = posixpath.normpath(posixpath.join(mdir, dep_raw) if mdir else dep_raw)
                if resolved in (".", "..") or resolved.startswith("../"):
                    return None
                # Skip paths already inside a seen directory tree.
                if any(resolved == d or resolved.startswith(d + "/") for d in seen_dirs):
                    continue
                frontier.append(resolved)
    return sorted(seen_dirs)



_PRISM_SELECTED_FORBIDDEN_ENV = (
    "CMUX_TUI_PREVIOUS_BIN",
    "CMUX_TUI_BIN",
    "CMUX_GHOSTTY_SRC",
    "RUSTFLAGS",
    "CARGO_ENCODED_RUSTFLAGS",
    "RUSTDOCFLAGS",
    "CARGO_UNSTABLE_BUILD_STD",
)
_PRISM_SELECTED_FORBIDDEN_ENV_PREFIXES = ("CARGO_CFG_", "CMUX_LIVE_", "CMUX_REAL_")
_PRISM_SELECTED_VALUE_FLAGS = frozenset(
    {
        "--test",
        "--bin",
        "--example",
        "--bench",
        "--profile",
        "--jobs",
        "-j",
        "--color",
        "--message-format",
        "--target-dir",
        "--timings",
        "--lockfile-path",
        "--artifact-dir",
    }
)


def _prism_collapse_paths(paths: Collection[str]) -> list[str]:
    out: list[str] = []
    for raw in sorted({p.strip().rstrip("/") for p in paths if p and p.strip().rstrip("/") not in ("", ".")}):
        if out and (raw == out[-1] or raw.startswith(out[-1] + "/")):
            continue
        out.append(raw)
    return out


def _prism_parse_selected_test_extra(repo: Path, extra: str) -> dict[str, object] | None:
    if not extra:
        return None
    try:
        payload = json.loads(extra)
    except ValueError:
        return None
    if not isinstance(payload, dict):
        return None
    cwd_raw = payload.get("cwd")
    argv_raw = payload.get("argv")
    if not isinstance(cwd_raw, str) or not cwd_raw or not isinstance(argv_raw, list) or not argv_raw:
        return None
    if not all(isinstance(a, str) for a in argv_raw):
        return None
    argv = list(argv_raw)
    if argv[0] == "--":
        return None
    try:
        rel_cwd = Path(cwd_raw).resolve().relative_to(repo.resolve()).as_posix()
    except (OSError, ValueError):
        return None
    if rel_cwd != WORKSPACE:
        return None
    if any(a in ("--ignored", "--include-ignored") for a in argv):
        return None
    packages: list[str] = []
    features: list[str] = []
    target = ""
    i = 0
    n = len(argv)
    while i < n:
        arg = argv[i]
        if arg == "--":
            break
        if (
            arg in ("--no-run", "--workspace", "--all", "--all-features", "--manifest-path", "-Z", "--config")
            or arg.startswith(("--manifest-path=", "-Z", "--config="))
        ):
            return None
        if arg in ("-p", "--package"):
            if i + 1 >= n or not argv[i + 1]:
                return None
            packages.append(argv[i + 1])
            i += 2
            continue
        if arg.startswith(("-p=", "--package=")):
            val = arg.split("=", 1)[1]
            if not val:
                return None
            packages.append(val)
            i += 1
            continue
        if arg in ("-F", "--features"):
            if i + 1 >= n:
                return None
            features.extend(tok for tok in re.split(r"[,\s]+", argv[i + 1]) if tok)
            i += 2
            continue
        if arg.startswith("--features="):
            features.extend(tok for tok in re.split(r"[,\s]+", arg.split("=", 1)[1]) if tok)
            i += 1
            continue
        if arg == "--target":
            if i + 1 >= n or not argv[i + 1]:
                return None
            target = argv[i + 1]
            i += 2
            continue
        if arg.startswith("--target="):
            target = arg.split("=", 1)[1]
            if not target:
                return None
            i += 1
            continue
        if arg in _PRISM_SELECTED_VALUE_FLAGS:
            if i + 1 >= n:
                return None
            i += 2
            continue
        i += 1
    if not packages:
        return None
    return {
        "cwd": rel_cwd,
        "argv": argv,
        "packages": packages,
        "features": sorted(set(features)),
        "target": target,
    }


def _prism_selected_test_env_fingerprint(e: Mapping[str, str], target: str) -> dict[str, object] | None:
    for key in _PRISM_SELECTED_FORBIDDEN_ENV:
        if (e.get(key) or "").strip():
            return None
    for key, val in e.items():
        if key.startswith(_PRISM_SELECTED_FORBIDDEN_ENV_PREFIXES) and (val or "").strip():
            return None
    runners: list[list[str]] = []
    for key in sorted(e):
        if not (key.startswith("CARGO_TARGET_") and key.endswith("_RUNNER")):
            continue
        val = (e.get(key) or "").strip()
        if not val:
            continue
        base = os.path.basename(val)
        if base not in ("wine", "wine64"):
            return None
        try:
            wproc = run_bounded([val, "--version"], capture_output=True, text=True, timeout=5, check=False)
            wver = wproc.stdout.splitlines()[0].strip() if (wproc.returncode == 0 and wproc.stdout.strip()) else ""
        except (OSError, subprocess.SubprocessError):
            wver = ""
        if not wver:
            return None
        runners.append([key, base, wver])
    try:
        cproc = run_bounded(["cargo", "--version"], capture_output=True, text=True, timeout=5, check=False)
        cver = cproc.stdout.splitlines()[0].strip() if (cproc.returncode == 0 and cproc.stdout.strip()) else ""
    except (OSError, subprocess.SubprocessError):
        cver = ""
    if not re.match(r"^cargo\s+\d+\.\d+\.\d+", cver):
        return None
    try:
        rproc = run_bounded(["rustc", "--version"], capture_output=True, text=True, timeout=5, check=False)
        rver = rproc.stdout.splitlines()[0].strip() if (rproc.returncode == 0 and rproc.stdout.strip()) else ""
    except (OSError, subprocess.SubprocessError):
        rver = ""
    if not re.match(r"^rustc\s+\d+\.\d+\.\d+", rver):
        return None
    mac_ver = platform.mac_ver()[0] if platform.system() == "Darwin" else ""
    fp: dict[str, object] = {
        "cargo_version": cver,
        "rustc_version": rver,
        "target": target or (e.get("CARGO_BUILD_TARGET") or "").strip(),
        "mac_ver": mac_ver,
    }
    if runners:
        fp["runners"] = runners
        fp["winedlloverrides"] = (e.get("WINEDLLOVERRIDES") or "").strip()
    return fp


def _prism_selected_test_closure(repo: Path, packages: list[str], features: list[str]) -> list[str] | None:
    try:
        with git_tree.GitTree(repo, "HEAD") as tree:
            index = _index(tree)
            ws_manifest = index.manifest(WORKSPACE, wrap_toml_error=True)
            if not isinstance(ws_manifest, dict):
                return None
            ws_table = ws_manifest.get("workspace")
            if not isinstance(ws_table, dict):
                return None
            members = [str(m).rstrip("/") for m in ws_table.get("members", []) if isinstance(m, str)]
            excludes = [str(x).rstrip("/") for x in ws_table.get("exclude", []) if isinstance(x, str)]

            def _is_member(sub: str) -> bool:
                return any(fnmatch.fnmatchcase(sub, pat) for pat in members) and not any(
                    fnmatch.fnmatchcase(sub, pat) for pat in excludes
                )

            resolved_dirs: dict[str, str] = {}
            missing: list[str] = []
            for pkg in packages:
                if pkg in resolved_dirs:
                    continue
                direct_sub = f"crates/{pkg}"
                direct_dir = f"{WORKSPACE}/{direct_sub}"
                if _is_member(direct_sub) and index.is_file(f"{direct_dir}/Cargo.toml"):
                    m = index.manifest(direct_dir, wrap_toml_error=True)
                    if isinstance(m, dict) and isinstance(m.get("package"), dict) and m["package"].get("name") == pkg:
                        resolved_dirs[pkg] = direct_dir
                        continue
                missing.append(pkg)

            if missing:
                pkg_map: dict[str, str] = {}
                root_pkg = ws_manifest.get("package")
                if isinstance(root_pkg, dict) and isinstance(root_pkg.get("name"), str) and root_pkg["name"]:
                    pkg_map[root_pkg["name"]] = WORKSPACE
                prefix = f"{WORKSPACE}/"
                cand_manifests = []
                for rel in index.entries:
                    if not rel.startswith(prefix) or not rel.endswith("/Cargo.toml"):
                        continue
                    sub = rel[len(prefix) : -len("/Cargo.toml")]
                    if _is_member(sub):
                        cand_manifests.append(rel)
                index.prefetch_blobs(cand_manifests)
                for rel in cand_manifests:
                    cdir = posixpath.dirname(rel)
                    m = index.manifest(cdir, wrap_toml_error=True)
                    if isinstance(m, dict) and isinstance(m.get("package"), dict):
                        name = m["package"].get("name")
                        if isinstance(name, str) and name:
                            pkg_map[name] = cdir
                for pkg in missing:
                    cdir = pkg_map.get(pkg)
                    if not cdir:
                        return None
                    resolved_dirs[pkg] = cdir

            closure: set[str] = set()
            for pkg in packages:
                cdir = resolved_dirs[pkg]
                closure.update(tested_crate_inputs(tree, cdir, features=features, references=True, binaries=False))
                for extra_path in READ_AT_TEST_TIME.get(cdir, ()):
                    closure.add(extra_path.rstrip("/"))
            collapsed = _prism_collapse_paths(closure)
            return collapsed or None
    except Exception:  # noqa: BLE001 - fail-closed on unreadable repo/manifests/promisor blobs
        return None


def _prism_parity_key(
    repo: Path,
    mode: str,
    base_sha: str,
    overlay_digest: str,
    env: Mapping[str, str] | None = None,
    *,
    extra: str = "",
) -> str | None:
    inputs = _PRISM_PARITY_INPUTS.get(mode)
    if not inputs:
        return None
    needs_base = mode not in (
        "member-tests",
        "daemon-tests",
        "host-identity",
        "sdk-rust",
        "sdk-msrv",
        "rust-workspace",
        "web",
        "cef-shim-cpp",
        "notices",
        "rust-check",
        "focused-test",
        "selected-test",
    )
    extra_closure_paths: list[str] = []
    if mode == "host-identity":
        try:
            c_dirs, c_files = crate_inputs(repo, "cmux-tui/crates/cmux-host")
        except Exception:  # noqa: BLE001 - fail-closed if crate graph cannot be read
            return None
        extra_closure_paths = sorted(set(c_dirs) | set(c_files))
        if not extra_closure_paths:
            return None
    elif mode == "sdk-rust":
        try:
            sdk_dirs, sdk_files = crate_inputs(repo, "cmux-tui/crates/cmux-sdk")
            sb_dirs, sb_files = crate_inputs(repo, "cmux-tui/crates/cmux-sidebar")
        except Exception:  # noqa: BLE001 - fail-closed if crate graph cannot be read
            return None
        extra_closure_paths = sorted(set(sdk_dirs) | set(sdk_files) | set(sb_dirs) | set(sb_files))
        if not extra_closure_paths:
            return None
    elif mode == "rust-workspace":
        ws_closure = _prism_workspace_closure(repo, extra)
        if not ws_closure:
            return None
        extra_closure_paths = ws_closure
    selected_env_fp: dict[str, object] | None = None
    if mode == "selected-test":
        parsed_sel = _prism_parse_selected_test_extra(repo, extra)
        if not parsed_sel:
            return None
        selected_env_fp = _prism_selected_test_env_fingerprint(
            os.environ if env is None else env,
            str(parsed_sel["target"]),
        )
        if not selected_env_fp:
            return None
        sel_closure = _prism_selected_test_closure(
            repo,
            list(parsed_sel["packages"]),
            list(parsed_sel["features"]),
        )
        if not sel_closure:
            return None
        extra_closure_paths = sel_closure
    if needs_base and not re.fullmatch(r"[0-9a-f]{40}", base_sha):
        return None
    specs = ["HEAD^{commit}"]
    if needs_base:
        specs.append(f"{base_sha}^{{commit}}")
    specs.extend(f"HEAD:{p}" for p in inputs)
    if needs_base:
        specs.extend(f"{base_sha}:{p}" for p in inputs)
    elif extra_closure_paths:
        specs.extend(f"HEAD:{p}" for p in extra_closure_paths)
    resolved = _prism_resolve_git_specs(repo, specs)
    if resolved is None:
        return None
    if not resolved[0].startswith("commit:"):
        return None
    n = len(inputs)
    e = os.environ if env is None else env
    if needs_base:
        if not resolved[1].startswith("commit:"):
            return None
        head_oids = [[p, oid] for p, oid in zip(inputs, resolved[2 : 2 + n])]
        base_oids = [[p, oid] for p, oid in zip(inputs, resolved[2 + n : 2 + 2 * n])]
        doc: dict[str, object] = {
            "schema": _PRISM_RUST_PARITY_SCHEMA,
            "mode": mode,
            "head_inputs": head_oids,
            "base_inputs": base_oids,
            "overlay_digest": overlay_digest,
            "platform": [platform.system(), platform.machine()],
            "zig_cpu": (e.get("CMUX_GHOSTTY_VT_ZIG_CPU") or "baseline").strip(),
        }
        if mode == "head-check":
            head_manifests = _prism_cargo_manifests_digest(repo, "HEAD")
            base_manifests = _prism_cargo_manifests_digest(repo, base_sha)
            if head_manifests is None or base_manifests is None:
                return None
            doc["head_cargo_manifests"] = head_manifests
            doc["base_cargo_manifests"] = base_manifests
    else:
        head_oids = [[p, oid] for p, oid in zip(inputs, resolved[1 : 1 + n])]
        doc = {
            "schema": _PRISM_RUST_PARITY_SCHEMA,
            "mode": mode,
            "extra": extra,
            "head_inputs": head_oids,
            "overlay_digest": overlay_digest,
            "platform": [platform.system(), platform.machine()],
            "zig_cpu": (e.get("CMUX_GHOSTTY_VT_ZIG_CPU") or "baseline").strip(),
            "test_shard": (e.get("ACPMUX_TEST_SHARD") or "").strip(),
            "dev_debug": (e.get("CARGO_PROFILE_DEV_DEBUG") or "").strip(),
            "fast_test_debug": (e.get("CARGO_PROFILE_FAST_TEST_DEBUG") or "").strip(),
        }
        if extra_closure_paths:
            closure_pairs = [[p, oid] for p, oid in zip(extra_closure_paths, resolved[1 + n :])]
            if mode == "rust-workspace" and any(oid == "missing" for _, oid in closure_pairs):
                return None
            doc["crate_closure"] = closure_pairs
        if mode == "notices":
            head_manifests = _prism_cargo_manifests_digest(repo, "HEAD")
            if head_manifests is None:
                return None
            doc["head_cargo_manifests"] = head_manifests
        elif mode == "cef-shim-cpp":
            try:
                cxx_proc = run_bounded(["clang++", "--version"], capture_output=True, text=True, timeout=5, check=False)
                cxx_ver = cxx_proc.stdout.splitlines()[0].strip() if (cxx_proc.returncode == 0 and cxx_proc.stdout.strip()) else "unknown"
            except (OSError, subprocess.SubprocessError):
                cxx_ver = "unknown"
            doc["cxx_version"] = cxx_ver
        elif mode == "focused-test":
            try:
                cproc = run_bounded(["cargo", "--version"], capture_output=True, text=True, timeout=5, check=False)
                cver = cproc.stdout.splitlines()[0].strip() if (cproc.returncode == 0 and cproc.stdout.strip()) else ""
            except (OSError, subprocess.SubprocessError):
                cver = ""
            if not re.match(r"^cargo\s+\d+\.\d+\.\d+", cver):
                return None
            doc["cargo_version"] = cver
        elif mode == "selected-test":
            if not selected_env_fp:
                return None
            doc["selected_env"] = selected_env_fp
    return hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _prism_ac_has_batch(sock_path: str, digest_hexes: list[str]) -> set[str]:
    unique = list(dict.fromkeys(d for d in digest_hexes if d))
    if not unique:
        return set()
    scoped_keys = [f"{_PRISM_RUST_PARITY_SCOPE}/{d}" for d in unique]
    body = json.dumps({"keys": scoped_keys}, separators=(",", ":")).encode("utf-8")
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "POST",
            "/v1/ac/has",
            body=body,
            headers={"Content-Type": "application/json", "Content-Length": str(len(body)), "Connection": "close"},
        )
        resp = conn.getresponse()
        raw = resp.read(262144)
        if resp.status != 200:
            return set()
        data = json.loads(raw.decode("utf-8"))
        present = data.get("present") if isinstance(data, dict) else None
        if not isinstance(present, list):
            return set()
        present_set = set(present)
        prefix = f"{_PRISM_RUST_PARITY_SCOPE}/"
        return {d for d in unique if (prefix + d) in present_set or d in present_set}
    except Exception:  # noqa: BLE001 - fail-open local cache
        return set()
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _prism_ac_has_one(sock_path: str, digest_hex: str) -> bool:
    key = f"{_PRISM_RUST_PARITY_SCOPE}/{digest_hex}"
    body = json.dumps({"keys": [key]}, separators=(",", ":")).encode("utf-8")
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "POST",
            "/v1/ac/has",
            body=body,
            headers={"Content-Type": "application/json", "Content-Length": str(len(body)), "Connection": "close"},
        )
        resp = conn.getresponse()
        raw = resp.read(65536)
        if resp.status != 200:
            return False
        data = json.loads(raw.decode("utf-8"))
        present = data.get("present") if isinstance(data, dict) else None
        return isinstance(present, list) and (key in present or digest_hex in present)
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _prism_ac_get(sock_path: str, digest_hex: str, expected_mode: str, expected_overlay: str) -> dict | None:
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{_PRISM_RUST_PARITY_SCOPE}/{digest_hex}", headers={"Connection": "close"})
        resp = conn.getresponse()
        raw = resp.read(_PRISM_MAX_BODY_BYTES + 4096)
        if resp.status != 200:
            return None
        data = json.loads(raw.decode("utf-8"))
        if (
            isinstance(data, dict)
            and data.get("schema") == _PRISM_RUST_PARITY_SCHEMA
            and data.get("ok") is True
            and data.get("mode") == expected_mode
            and (data.get("overlay_digest") or "") == expected_overlay
        ):
            return data
        return None
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _prism_ac_put(sock_path: str, digest_hex: str, mode: str, overlay_digest: str, verdict_line: str) -> bool:
    doc = {
        "schema": _PRISM_RUST_PARITY_SCHEMA,
        "ok": True,
        "mode": mode,
        "overlay_digest": overlay_digest,
        "verdict_line": verdict_line,
    }
    body = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{_PRISM_RUST_PARITY_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_RUST_PARITY_TTL_S),
                "Connection": "close",
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def prism_parity_check(
    repo: Path,
    mode: str,
    base_sha: str,
    state_file: Path,
    *,
    verdict_out: Path | None = None,
    extra: str = "",
    env: Mapping[str, str] | None = None,
) -> bool:
    """Probe local prismd L1 AC for `feat-parity-check.sh` / `cmux-next-member-tests.sh` pass."""
    sock_path = _prism_resolve_socket(env)
    if not sock_path:
        return False
    overlay_digest = _prism_repo_overlay_digest(repo, relevant_paths=_prism_mode_overlay_paths(mode))
    if overlay_digest is None:
        return False
    key = _prism_parity_key(repo, mode, base_sha, overlay_digest, env=env, extra=extra)
    if not key:
        return False
    try:
        state_file.write_text(
            json.dumps(
                {
                    "schema": _PRISM_RUST_PARITY_SCHEMA,
                    "mode": mode,
                    "key": key,
                    "overlay_digest": overlay_digest,
                },
                sort_keys=True,
                separators=(",", ":"),
            )
            + "\n",
            encoding="utf-8",
        )
    except OSError:
        pass
    if not _prism_ac_has_one(sock_path, key):
        return False
    hit = _prism_ac_get(sock_path, key, mode, overlay_digest)
    if hit is None:
        return False
    verdict_line = hit.get("verdict_line")
    if verdict_out is not None and isinstance(verdict_line, str) and verdict_line:
        try:
            verdict_out.write_text(verdict_line.rstrip("\n") + "\n", encoding="utf-8")
        except OSError:
            pass
    print(f"feat-parity-check ({mode}): prismd L1 AC hit (scope={_PRISM_RUST_PARITY_SCOPE}, key={key[:12]})")
    return True


def prism_parity_record(
    repo: Path,
    state_file: Path,
    *,
    verdict_file: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> bool:
    """Record a verified green `feat-parity-check.sh` clippy-changed / compile-rust run in prismd L1 AC."""
    if not _prism_write_allowed(env):
        return False
    sock_path = _prism_resolve_socket(env)
    if not sock_path:
        return False
    try:
        state = json.loads(state_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    if not isinstance(state, dict) or state.get("schema") != _PRISM_RUST_PARITY_SCHEMA:
        return False
    mode = state.get("mode")
    key = state.get("key")
    expected_overlay = state.get("overlay_digest")
    if not isinstance(mode, str) or not isinstance(key, str) or not isinstance(expected_overlay, str):
        return False
    current_overlay = _prism_repo_overlay_digest(repo, relevant_paths=_prism_mode_overlay_paths(mode))
    if current_overlay is None or current_overlay != expected_overlay:
        return False
    verdict_line = ""
    if verdict_file is not None and verdict_file.is_file():
        try:
            raw = verdict_file.read_text(encoding="utf-8", errors="replace").strip()
            if len(raw.encode("utf-8")) <= _PRISM_MAX_VERDICT_BYTES:
                verdict_line = raw
        except OSError:
            verdict_line = ""
    return _prism_ac_put(sock_path, key, mode, expected_overlay, verdict_line)



_PRISM_LIB_TESTS_OK_LINE_RE = re.compile(
    r"^test result: ok\. \d+ passed; 0 failed; \d+ ignored; \d+ measured; \d+ filtered out;"
)
_PRISM_LIB_TESTS_FORBIDDEN_ENV = (
    "CMUX_TUI_PREVIOUS_BIN",
    "CMUX_TUI_BIN",
    "CMUX_GHOSTTY_SRC",
    "CARGO_UNSTABLE_BUILD_STD",
    "RED_CRASH",
)


def _prism_lib_tests_parse_args(
    cargo_args: list[str],
    binary_args: list[str],
) -> dict[str, object] | None:
    if any(a in ("--ignored", "--include-ignored") for a in cargo_args) or any(
        a in ("--ignored", "--include-ignored") for a in binary_args
    ):
        return None
    features: list[str] = []
    target = ""
    i = 0
    n = len(cargo_args)
    while i < n:
        arg = cargo_args[i]
        if (
            arg in ("--all-features", "--manifest-path", "-Z", "--config")
            or arg.startswith(("--manifest-path=", "-Z", "--config="))
        ):
            return None
        if arg in ("-F", "--features"):
            if i + 1 >= n:
                return None
            features.extend(tok for tok in re.split(r"[,\s]+", cargo_args[i + 1]) if tok)
            i += 2
            continue
        if arg.startswith("--features="):
            features.extend(tok for tok in re.split(r"[,\s]+", arg.split("=", 1)[1]) if tok)
            i += 1
            continue
        if arg == "--target":
            if i + 1 >= n or not cargo_args[i + 1]:
                return None
            target = cargo_args[i + 1]
            i += 2
            continue
        if arg.startswith("--target="):
            target = arg.split("=", 1)[1]
            if not target:
                return None
            i += 1
            continue
        if arg in ("-p", "--package") or arg in _PRISM_SELECTED_VALUE_FLAGS:
            if i + 1 >= n:
                return None
            i += 2
            continue
        i += 1
    return {
        "cargo_args": list(cargo_args),
        "binary_args": list(binary_args),
        "features": sorted(set(features)),
        "target": target,
    }


def _prism_lib_tests_env_fingerprint(e: Mapping[str, str], target: str) -> dict[str, object] | None:
    if (e.get("CMUX_LIB_TESTS_SERIAL") or "").strip() == "1":
        return None
    for key in _PRISM_LIB_TESTS_FORBIDDEN_ENV:
        if (e.get(key) or "").strip():
            return None
    for key, val in e.items():
        if key.startswith(_PRISM_SELECTED_FORBIDDEN_ENV_PREFIXES) and (val or "").strip():
            return None
        if key.startswith("CARGO_TARGET_") and key.endswith("_RUNNER") and (val or "").strip():
            return None
    try:
        cproc = run_bounded(["cargo", "--version"], capture_output=True, text=True, timeout=5, check=False)
        cver = cproc.stdout.splitlines()[0].strip() if (cproc.returncode == 0 and cproc.stdout.strip()) else ""
    except (OSError, subprocess.SubprocessError):
        cver = ""
    if not re.match(r"^cargo\s+\d+\.\d+\.\d+", cver):
        return None
    try:
        rproc = run_bounded(["rustc", "--version"], capture_output=True, text=True, timeout=5, check=False)
        rver = rproc.stdout.splitlines()[0].strip() if (rproc.returncode == 0 and rproc.stdout.strip()) else ""
    except (OSError, subprocess.SubprocessError):
        rver = ""
    if not re.match(r"^rustc\s+\d+\.\d+\.\d+", rver):
        return None
    mac_ver = platform.mac_ver()[0] if platform.system() == "Darwin" else ""
    return {
        "platform": [platform.system(), platform.machine()],
        "mac_ver": mac_ver,
        "cargo_version": cver,
        "rustc_version": rver,
        "target": target or (e.get("CARGO_BUILD_TARGET") or "").strip(),
        "rustflags": (e.get("RUSTFLAGS") or "").strip(),
        "cargo_encoded_rustflags": (e.get("CARGO_ENCODED_RUSTFLAGS") or "").strip(),
        "rustdocflags": (e.get("RUSTDOCFLAGS") or "").strip(),
        "zig_cpu": (e.get("CMUX_GHOSTTY_VT_ZIG_CPU") or "baseline").strip(),
        "dev_debug": (e.get("CARGO_PROFILE_DEV_DEBUG") or "").strip(),
        "fast_test_debug": (e.get("CARGO_PROFILE_FAST_TEST_DEBUG") or "").strip(),
    }


def prism_lib_tests_check(
    repo: Path,
    cwd: Path,
    list_file: Path,
    logdir: Path,
    state_file: Path,
    cargo_args: list[str],
    binary_args: list[str],
    *,
    env: Mapping[str, str] | None = None,
) -> dict[str, object] | None:
    """Batch-probe prismd L1 AC for each library test binary listed by cargo-lib-tests-at-once.sh."""
    e = os.environ if env is None else env
    sock_path = _prism_resolve_socket(e)
    if not sock_path:
        return None
    try:
        rel_cwd = cwd.resolve().relative_to(repo.resolve()).as_posix()
    except (OSError, ValueError):
        return None
    if rel_cwd != WORKSPACE:
        return None
    parsed = _prism_lib_tests_parse_args(cargo_args, binary_args)
    if parsed is None:
        return None
    env_fp = _prism_lib_tests_env_fingerprint(e, str(parsed["target"]))
    if env_fp is None:
        return None
    mode = "lib-tests-pkg"
    overlay_digest = _prism_repo_overlay_digest(repo, relevant_paths=_prism_mode_overlay_paths(mode))
    if overlay_digest is None:
        return None
    try:
        raw_rows = list_file.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None
    rows: list[tuple[int, str, str, str]] = []
    repo_resolved = repo.resolve()
    for idx, line in enumerate(raw_rows):
        parts = line.split("\t")
        if len(parts) < 5:
            return None
        _name, _exe, root_raw, src_rel, pkg = parts[0], parts[1], parts[2], parts[3], parts[4]
        try:
            rel_dir = Path(root_raw).resolve().relative_to(repo_resolved).as_posix()
        except (OSError, ValueError):
            return None
        if not (rel_dir == WORKSPACE or rel_dir.startswith(f"{WORKSPACE}/")):
            return None
        rows.append((idx, pkg, rel_dir, src_rel))
    if not rows:
        return None

    static_inputs = list(_PRISM_PARITY_INPUTS[mode])
    closures: dict[int, list[str]] = {}
    all_paths: set[str] = set(static_inputs)
    features = list(parsed["features"])
    try:
        with git_tree.GitTree(repo, "HEAD") as tree:
            for idx, _pkg, rel_dir, _src_rel in rows:
                cset = set(tested_crate_inputs(tree, rel_dir, features=features, references=True, binaries=False))
                for extra_path in READ_AT_TEST_TIME.get(rel_dir, ()):
                    cset.add(extra_path.rstrip("/"))
                collapsed = _prism_collapse_paths(cset)
                if not collapsed:
                    return None
                closures[idx] = collapsed
                all_paths.update(collapsed)
    except Exception:  # noqa: BLE001 - fail-closed on unreadable repo/manifests/promisor blobs
        return None

    sorted_paths = sorted(all_paths)
    specs = ["HEAD^{commit}"] + [f"HEAD:{p}" for p in sorted_paths]
    resolved = _prism_resolve_git_specs(repo, specs)
    if resolved is None or not resolved[0].startswith("commit:"):
        return None
    oid_map = dict(zip(sorted_paths, resolved[1:]))
    static_oids = [[p, oid_map[p]] for p in static_inputs]

    entries: dict[str, dict[str, object]] = {}
    all_keys: list[str] = []
    for idx, pkg, rel_dir, src_rel in rows:
        crate_oids = [[p, oid_map[p]] for p in closures[idx]]
        doc = {
            "schema": _PRISM_RUST_PARITY_SCHEMA,
            "mode": mode,
            "pkg": pkg,
            "crate_dir": rel_dir,
            "src_rel": src_rel,
            "cargo_args": parsed["cargo_args"],
            "binary_args": parsed["binary_args"],
            "head_inputs": static_oids,
            "crate_closure": crate_oids,
            "overlay_digest": overlay_digest,
            "env": env_fp,
        }
        key = hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
        entries[str(idx)] = {"pkg": pkg, "key": key, "hit": False}
        all_keys.append(key)

    present = _prism_ac_has_batch(sock_path, all_keys)
    hits_count = 0
    for idx, pkg, _rel_dir, _src_rel in rows:
        entry = entries[str(idx)]
        key = str(entry["key"])
        if key not in present:
            continue
        hit_doc = _prism_ac_get(sock_path, key, mode, overlay_digest)
        if hit_doc is None:
            continue
        verdict_line = hit_doc.get("verdict_line")
        if not isinstance(verdict_line, str) or not _PRISM_LIB_TESTS_OK_LINE_RE.match(verdict_line.strip()):
            continue
        vline = verdict_line.strip()
        hit_log = logdir / f"prism-hit-{idx}.log"
        try:
            hit_log.write_text(
                f"cargo-lib-tests-at-once ({pkg}): prismd L1 AC hit (key={key[:12]})\n\n{vline}\n",
                encoding="utf-8",
            )
        except OSError:
            continue
        entry["hit"] = True
        hits_count += 1

    state_doc = {
        "schema": _PRISM_RUST_PARITY_SCHEMA,
        "mode": mode,
        "overlay_digest": overlay_digest,
        "entries": entries,
    }
    try:
        state_file.write_text(
            json.dumps(state_doc, sort_keys=True, separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
    except OSError:
        return None
    return {"checked": len(rows), "hits": hits_count}


def prism_lib_tests_record(
    repo: Path,
    logdir: Path,
    state_file: Path,
    passed_indices: list[int],
    *,
    env: Mapping[str, str] | None = None,
) -> int:
    """Record verified green per-package library test results in prismd L1 AC."""
    if not passed_indices or not _prism_write_allowed(env):
        return 0
    sock_path = _prism_resolve_socket(env)
    if not sock_path:
        return 0
    try:
        state = json.loads(state_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return 0
    mode = "lib-tests-pkg"
    if not isinstance(state, dict) or state.get("schema") != _PRISM_RUST_PARITY_SCHEMA or state.get("mode") != mode:
        return 0
    expected_overlay = state.get("overlay_digest")
    entries = state.get("entries")
    if not isinstance(expected_overlay, str) or not isinstance(entries, dict):
        return 0
    current_overlay = _prism_repo_overlay_digest(repo, relevant_paths=_prism_mode_overlay_paths(mode))
    if current_overlay is None or current_overlay != expected_overlay:
        return 0
    recorded = 0
    for idx in passed_indices:
        entry = entries.get(str(idx))
        if not isinstance(entry, dict) or entry.get("hit") is True:
            continue
        key = entry.get("key")
        if not isinstance(key, str) or not key:
            continue
        log_path = logdir / f"{idx}.log"
        try:
            lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        if any(ln.startswith("test result: FAILED.") for ln in lines):
            continue
        ok_lines = [ln.strip() for ln in lines if _PRISM_LIB_TESTS_OK_LINE_RE.match(ln.strip())]
        if not ok_lines:
            continue
        verdict_line = ok_lines[-1]
        if len(verdict_line.encode("utf-8")) > _PRISM_MAX_VERDICT_BYTES:
            continue
        if _prism_ac_put(sock_path, key, mode, expected_overlay, verdict_line):
            recorded += 1
    return recorded


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    failed = sub.add_parser("failed", help="print the failing test names of a cargo test log")
    failed.add_argument("log", type=Path)
    scope = sub.add_parser("touches", help="whether the changed paths on stdin touch a crate's test inputs")
    scope.add_argument("crate", help="the crate's directory, relative to the repository")
    scope.add_argument("--repo", type=Path, default=Path("."))
    one = sub.add_parser("judge", help="judge a red head run against its retry and the base replay")
    one.add_argument("--head", required=True, type=Path)
    one.add_argument("--retry", type=Path)
    one.add_argument("--base", type=Path)
    one.add_argument("--job", default="cargo test")
    one.add_argument("--recent-base", type=Path, help="the base branch's own last whole log of the job")
    one.add_argument("--recent-base-label", default="the base branch's last run")
    pchk = sub.add_parser("prism-check", help="probe local prismd L1 AC for Rust parity / member-tests pass")
    pchk.add_argument("--repo", type=Path, default=Path("."))
    pchk.add_argument("--mode", required=True, choices=tuple(_PRISM_PARITY_INPUTS))
    pchk.add_argument("--base", default="")
    pchk.add_argument("--extra", default="")
    pchk.add_argument("--state", required=True, type=Path)
    pchk.add_argument("--verdict-out", type=Path)
    prec = sub.add_parser("prism-record", help="record a verified green Rust parity / member-tests pass")
    prec.add_argument("--repo", type=Path, default=Path("."))
    prec.add_argument("--state", required=True, type=Path)
    prec.add_argument("--verdict-file", type=Path)
    plchk = sub.add_parser("prism-lib-check", help="batch-probe prismd L1 AC for cargo-lib-tests-at-once packages")
    plchk.add_argument("--repo", type=Path, default=Path("."))
    plchk.add_argument("--cwd", required=True, type=Path)
    plchk.add_argument("--list", required=True, type=Path)
    plchk.add_argument("--logdir", required=True, type=Path)
    plchk.add_argument("--state", required=True, type=Path)
    plchk.add_argument("--cargo-args-json", required=True)
    plchk.add_argument("--binary-args-json", required=True)
    plrec = sub.add_parser("prism-lib-record", help="record verified green cargo-lib-tests-at-once packages")
    plrec.add_argument("--repo", type=Path, default=Path("."))
    plrec.add_argument("--logdir", required=True, type=Path)
    plrec.add_argument("--state", required=True, type=Path)
    plrec.add_argument("--passed-indices", default="")
    args = parser.parse_args(argv)
    if args.command == "prism-check":
        return (
            0
            if prism_parity_check(
                args.repo,
                args.mode,
                args.base,
                args.state,
                verdict_out=args.verdict_out,
                extra=args.extra,
            )
            else 1
        )
    if args.command == "prism-record":
        prism_parity_record(args.repo, args.state, verdict_file=args.verdict_file)
        return 0
    if args.command == "prism-lib-check":
        try:
            cargs = json.loads(args.cargo_args_json)
            bargs = json.loads(args.binary_args_json)
        except ValueError:
            return 0
        if isinstance(cargs, list) and isinstance(bargs, list):
            prism_lib_tests_check(
                args.repo,
                args.cwd,
                args.list,
                args.logdir,
                args.state,
                [str(x) for x in cargs],
                [str(x) for x in bargs],
            )
        return 0
    if args.command == "prism-lib-record":
        indices: list[int] = []
        for tok in args.passed_indices.split(","):
            tok = tok.strip()
            if tok.isdigit():
                indices.append(int(tok))
        prism_lib_tests_record(args.repo, args.logdir, args.state, indices)
        return 0
    if args.command == "touches":
        hits = touches(args.repo, args.crate, [line.strip() for line in sys.stdin if line.strip()])
        for path in hits[:20]:
            print(path)
        if len(hits) > 20:
            print(f"... and {len(hits) - 20} more")
        return 0 if hits else 1
    if args.command == "failed":
        print("\n".join(failed_names(args.log.read_text(errors="replace"))))
        return 0
    own, notes = judge(read_text(args.head), read_text(args.retry), read_text(args.base), args.job,
                       read_text(args.recent_base), args.recent_base_label)
    for note in notes:
        print(note)
    print(f"{args.job}: " + ("a red is the change's own" if own else "no red is the change's own"))
    return 1 if own else 0


if __name__ == "__main__":
    sys.exit(main())
