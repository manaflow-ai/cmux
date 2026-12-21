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
- A test that failed on the head and passed when run again alone is a flake: it warns.
- The rest are judged by scripts/ci/test_reds.py, the one per-test classifier for "red on the base, so not ours":
  a test the base fails too warns as a base red; a test that passes or does not exist on the base, a crash
  (signal, abort) and a cut-short run (a test binary that printed no `test result:`) are the change's own red.
- A red run that names no failing test (a compile error) is the change's own red.
"""
from __future__ import annotations

import argparse
import bisect
import importlib.util
import os
import posixpath
import re
import signal
import subprocess
import sys
import tomllib
from pathlib import Path

# By name, never by path: one module object (and one Unreadable class) for a caller that also imports it, such as
# tests/test_base_red_excuse.py, which hands crate_inputs a GitTree of its own, and the tests that load test_reds.py
# (cmux tests/test_script_module_loads.py: a path load here made a second test_reds object).
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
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
    return b"include!(" in data or b"include_str!(" in data or b"include_bytes!(" in data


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
        """Missing OIDs among all .rs and Cargo.toml blobs in the tree, probed ONCE via rev-list --missing=print
        (never fetching, and 6x fewer OIDs than probing every blob in the repository)."""
        tree = self.tree
        if tree._missing is not None:
            return tree._missing
        if self._cargo_missing is not None:
            return self._cargo_missing
        oids = sorted(self._cargo_oids)
        if not oids:
            self._cargo_missing = set()
            return self._cargo_missing
        try:
            proc = subprocess.Popen(
                ["git", "-C", str(tree.root), *git_tree.MISSING_ARGS],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=git_tree._env(), start_new_session=True,
            )
        except OSError as why:
            raise git_tree.Unreadable(f"git rev-list failed in {tree.root}: {why}") from None
        try:
            out, err = proc.communicate("".join(f"{oid}\n" for oid in oids).encode(), timeout=git_tree.GIT_SECONDS)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            proc.communicate()
            raise git_tree.Unreadable(
                f"git rev-list in {tree.root} could not say within {git_tree.GIT_SECONDS} s which of "
                f"{len(oids)} blobs this clone holds"
            ) from None
        if proc.returncode:
            raise git_tree.Unreadable(
                f"git rev-list failed in {tree.root}: " + err.decode(errors="replace").strip()[:500]
            )
        present = {
            line.split()[0] for line in out.decode(errors="replace").splitlines()
            if line and not line.startswith("?")
        }
        self._cargo_missing = {oid for oid in oids if oid not in present}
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

    def workspace_shared(self) -> dict:
        if self._shared is None:
            self._shared = tomllib.loads(self._text_strict(f"{WORKSPACE}/Cargo.toml")).get("workspace", {}).get(
                "dependencies", {}
            )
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
        try:
            parsed = tomllib.loads(self._text_strict(manifest_path))
        except tomllib.TOMLDecodeError as why:
            self.manifest_errors[crate] = why
            if wrap_toml_error:
                raise ValueError(f"{manifest_path} does not parse: {why}") from why
            raise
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
        zero pipe deadlocks, 128x fewer pipe flushes than reading one blob at a time)."""
        if not self._complete_dirs:
            return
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
            if oid not in self.raw_blobs and oid not in oid_to_path:
                oid_to_path[oid] = path
        if not oid_to_path:
            return
        missing = self._missing_cargo_oids()
        tree = self.tree
        for oid, path in oid_to_path.items():
            if oid in missing:
                raise tree._needs_full_tree(path, oid)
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
                # For .rs files containing no directives/relative refs and no binary NUL, retain empty bytes
                # instead of ~150 MB of source text across the whole workspace.
                if path.endswith(".rs") and b"\0" not in data[:git_tree.BINARY_PROBE] and not _has_include_macro(data) \
                        and b"../" not in data and b"#[path" not in data and b"# [path" not in data:
                    raw_blobs[oid] = b""
                else:
                    raw_blobs[oid] = data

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
    text = index.read_source_for_compile(source, is_build_rs)
    if text is None:
        index.compiled_named[key] = _EMPTY_FS
        return _EMPTY_FS
    here = posixpath.dirname(source)
    compiled: set[str] = set()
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
    text = index.read_source_for_runtime(source)
    if text is None:
        index.runtime_named[key] = _EMPTY_FS
        return _EMPTY_FS
    here = posixpath.dirname(source)
    at_run_time: set[str] = set()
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
    notes = [f"::warning title={job} (flaky)::{name} failed, then passed run again alone" for name in sorted(flaky)]
    if not found.failed and not found.crashes and not found.truncated:
        return True, notes + [f"::error title={job}::cargo test failed and named no failing test (a compile error?); "
                              "see the step's log"]
    bases = [(label, log) for label, log in (("the merge base", base), (recent_label, recent)) if log is not None]
    verdict = (test_reds.classify_any(without_failures(head, flaky), bases, job) if len(bases) > 1 or recent
               else test_reds.classify(without_failures(head, flaky), base, job, "the merge base"))
    if verdict is None:
        # Every failing test was a flake.
        return False, notes
    if verdict.own:
        return True, notes + [f"::error title={job}::{reason}" for reason in verdict.reasons]
    where = "the merge base" if not recent else "the base"
    return False, notes + [f"::warning title={job} (base red)::{name} fails on {where} too"
                           for name in verdict.shared]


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
    args = parser.parse_args(argv)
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
