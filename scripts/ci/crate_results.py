#!/usr/bin/env python3
"""Test results per workspace crate, for ci/steps.toml's `cmux-next-daemon-tests` step.

That step's own key (scripts/ci/ci_steps.py, "Step results by input hash") covers every file under cmux-tui/**, so any
change in the workspace, a pull request's next head or a base move all change it: in its first day the store answered 1
hit in 510 lookups (2026-11-25). Inside the step the work is per crate. `cargo test -p A -p B ... cmux_next_`. So each
crate the step tests gets a key of its own, the sha256 over:

  - the crate's name and the test targets the step runs for it (scripts/ci/cmux-next-daemon-test-packages.sh);
  - every tracked file (path, mode, blob id) of the crate and of each package it reaches through a path dependency
    (normal, dev, build, target-specific; `workspace = true` through [workspace.dependencies]), transitively, a file
    belonging to the deepest package folder that holds it;
  - every tracked file under a path a source of those packages names with `../` (include_str!, a test's fixture
    folder): a literal that leaves the crate pulls in what it points at, the whole folder for a folder;
  - SHARED (the workspace manifest, Cargo.lock, the toolchain pin, cargo's config, [patch] folders, the ghostty-next
    gitlink, the Zig pin, the step's scripts and this file), the step's table entry and the machine kind.

`plan` asks the controller's step-result store (the same StepResults, step name `crate.<name>`) for each key and prints
the cargo arguments for the crates that missed, REUSED_ALL when every crate hit (the step then skips its toolchain, its
target restore and cargo). `post` stores a pass for each crate that ran in parallel. When given `--status STATUS --log LOG` on a
failed run (`--no-fail-fast`), it parses Cargo's test log fail-closed: only crates whose every expected test target is
unambiguous and emitted `test result: ok.` with zero failures/compile errors store a pass, and any audited crate that
failed posts an audit eviction (`fail`). AUDIT_PERCENT of hits run anyway, as for steps. A plan it cannot make (a
`--workspace` fallback, an unreadable manifest, no store) prints the arguments it was given: every crate runs.
Off: CI_STEP_RESULTS=off, as for steps.

A change reaches a crate when one of its paths (CI_PATHS_FILE: the pull request's diff, which ci_steps hands a step)
is one of the crate's key inputs above, a deleted path counting as its old package's. A crate no changed path reaches
does not run, store or no store: its key is the base's, so its result is the base's (the trust routing gives the
step's `inputs`, at crate grain). An iOS or mobile Rust change (cmux-mobile-*, cmux-terminal-projection: 46 of the
workspace's 200 packages no tested crate reaches) runs none. An unknown change, a pipeline path (ci_steps.
PIPELINE_PATHS), SHARED, or a path of the step's inputs no package holds (schemas/settings, a step script) reaches all.

  crate_results.py plan STATE -- ARGS...   ARGS: the packages script's output; STATE: a file `post` reads
  crate_results.py post STATE [--status CODE] [--log CARGO_LOG]
  crate_results.py replay [--commits N]    the hit share crate keys would have had over the last N first-parent
                                           commits of HEAD that touched the step's inputs, against the step's key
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
import time
import tomllib
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_steps  # noqa: E402
import result_key  # noqa: E402  (the one result key, cmuxterm-hq RFD 0217 part 2)

ROOT = ci_steps.ROOT
STEP = "cmux-next-daemon-tests"
WORKSPACE = "cmux-tui"
CRATE_KEY_VERSION = 1
REUSED_ALL = "REUSED_ALL"  # plan's answer when every crate hit: an empty answer means it failed, and all run
SHARED = (
    "cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml", "cmux-tui/.cargo/config.toml",
    ".cargo/config.toml", "ghostty-next", "scripts/ci/zig-tarballs.sha256",
    "scripts/ci/cmux-next-daemon-test-packages.sh", "scripts/cmux-next/cargo-locks.py", "scripts/ci/crate_results.py",
    "scripts/ci/result_key.py",
)
RUNTIME_DEP_SECTIONS = ("dependencies", "build-dependencies")
DEP_SECTIONS = ("dependencies", "dev-dependencies", "build-dependencies")
TARGET_EXCLUDED_DIRS = ("benches/", "examples/")
DEP_EXCLUDED_DIRS = ("tests/", "benches/", "examples/")
INNER_CFG_TEST_RE = re.compile(
    r"\A(?:\s*(?://[^\n]*\n|/\*.*?\*/))*\s*#!\[cfg\((?:test|all\(test\b[^)]*\))\)\]",
    re.S,
)
MOD_DECL_RE = re.compile(r"(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*;")
ATTR_MOD_RE = re.compile(
    r"((?:#\[[^\]]*\]\s*)*)(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*;",
    re.S,
)
CFG_TEST_ATTR_RE = re.compile(r"#\[cfg\((?:test|all\(test\b[^)]*\))\)\]")
PATH_ATTR_RE = re.compile(r'#\[path\s*=\s*"([^"\\\n]+)"\]')
INCLUDE_MACRO_RE = re.compile(r'\binclude(?:_str|_bytes)?!\s*\(\s*"([^"\\\n]+)"\s*\)')


def _preceding_attrs(txt: str, pos: int) -> str:
    """Return the contiguous `(?:#\\[[^\\]]*\\]\\s*)*` slice immediately before `pos` without regex backtracking."""
    cur = pos
    while cur > 0:
        i = cur
        while i > 0 and txt[i - 1].isspace():
            i -= 1
        if i <= 0 or txt[i - 1] != "]":
            break
        open_idx = txt.rfind("#[", 0, i - 1)
        if open_idx < 0:
            break
        if "]" in txt[open_idx + 2 : i - 1]:
            break
        cur = open_idx
    return txt[cur:pos]
LITERAL = re.compile(rb'"([^"\\\n]{1,240})"')
CLIMB = re.compile(r"\.\.(?:/\.\.)*/?")
# Bare ".." / "../" directly in a string predicate, comparison, or match pattern (e.g.
# `!matches!(name, "." | "..")` or `file.strip_prefix("../")`) is string inspection, not a
# relative path climb against another literal in the file.
NON_PATH_CLIMB_BEFORE_RE = re.compile(
    rb'(?:\.(?:strip_prefix|strip_suffix|starts_with|ends_with|contains|find|rfind|trim_start_matches|trim_end_matches)\s*\(\s*$'
    rb'|(?:==|!=|\|)\s*$'
    rb'|\bmatches!\s*\([^;\n)]*,\s*$)'
)
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
RUNNING_RE = re.compile(
    r"^\s*Running\s+(?:(unittests)\s+)?(\S+)\s+\([^)]*/deps/([A-Za-z0-9_-]+)-[0-9a-f]{8,}(?:\.exe)?\)\s*$"
)
DOC_TESTS_RE = re.compile(r"^\s*Doc-tests\s+")
TEST_RESULT_RE = re.compile(
    r"^test result:\s+(ok|FAILED)\.\s+(\d+)\s+passed;\s+(\d+)\s+failed;\s+(\d+)\s+ignored;"
)
COMPILE_ERR_RE = re.compile(r"^error(?:\[E\d+\])?:\s+could not compile `([^`]+)`")
CARGO_ABORT_RE = re.compile(r"^(?:error:\s+test failed\b|Caused by:\s+process didn't exit successfully\b)")

Files = dict[str, tuple[str, str]]  # path -> (mode, object id)
Reader = Callable[[str], bytes | None]


def norm(path: str) -> str | None:
    """A repository-relative path, or None for one outside the repository."""
    p = posixpath.normpath(path)
    if p == ".":
        return ""
    return None if p.startswith("../") or p == ".." else p


def manifest(read: Reader, folder: str) -> dict | None:
    raw = read(f"{folder}/Cargo.toml" if folder else "Cargo.toml")
    if raw is None:
        return None
    try:
        return tomllib.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, tomllib.TOMLDecodeError):
        return None


def path_deps(folder: str, doc: dict, workspace_paths: dict[str, str], *, include_dev: bool = True) -> set[str]:
    """The folders of a package's path dependencies (every target; dev-dependencies only when include_dev=True)."""
    sections = DEP_SECTIONS if include_dev else RUNTIME_DEP_SECTIONS
    tables = [doc.get(s, {}) for s in sections]
    for spec in (doc.get("target") or {}).values():
        if isinstance(spec, dict):
            tables += [spec.get(s, {}) for s in sections]
    found = set()
    for table in tables:
        if not isinstance(table, dict):
            continue
        for name, spec in table.items():
            if not isinstance(spec, dict):
                continue
            if isinstance(spec.get("path"), str):
                p = norm(posixpath.join(folder, spec["path"]))
            elif spec.get("workspace") is True:
                p = workspace_paths.get(name)
            else:
                continue
            if p is not None:
                found.add(p)
    return found


class Workspace:
    """The cmux-tui workspace's packages, their path-dependency graph and the files each one owns."""

    def __init__(self, files: Files, read: Reader) -> None:
        self.files = files
        self.read = read
        root = manifest(read, WORKSPACE)
        if root is None or "workspace" not in root:
            raise ValueError(f"{WORKSPACE}/Cargo.toml has no [workspace]")
        ws = root["workspace"]
        self.workspace_paths = {
            name: p for name, spec in (ws.get("dependencies") or {}).items()
            if isinstance(spec, dict) and isinstance(spec.get("path"), str)
            and (p := norm(posixpath.join(WORKSPACE, spec["path"]))) is not None
        }
        self.patches = sorted(
            p for table in (root.get("patch") or {}).values() if isinstance(table, dict)
            for spec in table.values() if isinstance(spec, dict) and isinstance(spec.get("path"), str)
            and (p := norm(posixpath.join(WORKSPACE, spec["path"]))) is not None
        )
        self.docs: dict[str, dict] = {}  # package folder -> its manifest
        self.names: dict[str, str] = {}  # package name -> folder
        self.deps: dict[str, set[str]] = {}
        self.runtime_deps: dict[str, set[str]] = {}
        todo = [p for m in ws.get("members", []) if (p := norm(posixpath.join(WORKSPACE, m))) is not None]
        if "package" in root:
            todo.append(WORKSPACE)
        todo += self.patches
        while todo:
            folder = todo.pop()
            if folder in self.docs:
                continue
            doc = manifest(read, folder)
            if doc is None or "package" not in doc:
                continue
            self.docs[folder] = doc
            name = doc["package"].get("name")
            if isinstance(name, str):
                self.names.setdefault(name, folder)
            self.deps[folder] = path_deps(folder, doc, self.workspace_paths, include_dev=True)
            self.runtime_deps[folder] = path_deps(folder, doc, self.workspace_paths, include_dev=False)
            todo += sorted(self.deps[folder])
        # Each tracked file belongs to the deepest package folder that holds it.
        self.owned: dict[str, list[str]] = {f: [] for f in self.docs}
        for path in files:
            parts = path.split("/")
            for i in range(len(parts) - 1, -1, -1):
                folder = "/".join(parts[:i])
                if folder in self.owned:
                    self.owned[folder].append(path)
                    break
        self.under: dict[str, list[str]] = {}  # folder -> every tracked path below it
        for path in files:
            for i in range(1, path.count("/") + 1):
                self.under.setdefault(path.rsplit("/", i)[0], []).append(path)
        self.dirs = self.under.keys()
        self._escapes: dict[str, list[str]] = {}
        self._dep_cfg_test: dict[str, tuple[set[str], set[tuple[str, str]], set[str]]] = {}
        self._closure_cache: dict[str, list[str]] = {}
        self._relevant_owned_cache: dict[tuple[bool, str], list[str]] = {}
        self.gone: set[str] = set()  # deleted paths `reaches` lets a `../` name resolve to

    def closure(self, folder: str) -> list[str]:
        """Target crate plus transitive path dependencies.

        The target crate itself includes its dependencies, build-dependencies, and dev-dependencies;
        transitive dependencies follow only dependencies and build-dependencies (Cargo never builds
        a dependency crate's dev-dependencies).
        """
        cached = self._closure_cache.get(folder)
        if cached is not None:
            return cached
        if folder not in self.docs:
            return []
        seen = {folder}
        todo = list(self.deps[folder])
        while todo:
            f = todo.pop()
            if f in seen or f not in self.docs:
                continue
            seen.add(f)
            todo += self.runtime_deps[f]
        result = sorted(seen)
        self._closure_cache[folder] = result
        return result

    def _dep_bin_rel(self, dep_folder: str, rel: str) -> bool:
        """True when `rel` is a default binary target (src/main.rs or src/bin/**) of a library dependency."""
        if not (rel == "src/main.rs" or rel.startswith("src/bin/")):
            return False
        if not self.has_lib(dep_folder):
            return False
        doc = self.docs.get(dep_folder, {})
        lib_cfg = doc.get("lib")
        lib_rel = (lib_cfg.get("path", "src/lib.rs") if isinstance(lib_cfg, dict) else "src/lib.rs")
        lib_rel = lib_rel.replace("\\", "/").removeprefix("./")
        if rel == lib_rel:
            return False
        pkg_build = (doc.get("package") or {}).get("build")
        if isinstance(pkg_build, str) and rel == pkg_build.replace("\\", "/").removeprefix("./"):
            return False
        return True

    def _dep_cfg_test_info(self, dep_folder: str) -> tuple[set[str], set[tuple[str, str]], set[str]]:
        """Fail-closed (proven_files, proven_mods, ungated_files) under dep_folder/src/ never compiled for a lib dep.

        Propagates to fixed point across `#[cfg(test)]`, `#[path = "..."] mod ...;`, and default binary targets
        (`src/main.rs`, `src/bin/**` when the dependency has a `[lib]`). Any ungated `mod` or `include!` from a
        live file keeps the target included.
        """
        cached = self._dep_cfg_test.get(dep_folder)
        if cached is not None:
            return cached
        prefix = f"{dep_folder}/src/"
        src_rs = [p for p in self.owned.get(dep_folder, ()) if p.startswith(prefix) and p.endswith(".rs")]
        inner_cfg: set[str] = set()
        bin_files: set[str] = set()
        edges: dict[str, list[tuple[bool, str, object]]] = {}
        for p in src_rs:
            rel = p[len(dep_folder) + 1:]
            if self._dep_bin_rel(dep_folder, rel):
                bin_files.add(p)
            raw = self.read(p)
            if raw is None:
                continue
            txt = raw.decode("utf-8", "replace")
            if "#![" in txt and INNER_CFG_TEST_RE.match(txt):
                inner_cfg.add(p)
            has_mod = "mod" in txt and ";" in txt
            has_inc = "include" in txt and "!" in txt
            if not has_mod and not has_inc:
                continue
            base = posixpath.basename(p)
            d = posixpath.dirname(p)
            child_dir = d if base in ("lib.rs", "main.rs", "mod.rs") else p[:-3]
            file_edges: list[tuple[bool, str, object]] = []
            if has_mod:
                for m in MOD_DECL_RE.finditer(txt):
                    attrs = _preceding_attrs(txt, m.start())
                    mod_name = m.group(1)
                    is_cfg = ("cfg(" in attrs) and (CFG_TEST_ATTR_RE.search(attrs) is not None)
                    pm = PATH_ATTR_RE.search(attrs) if ("path" in attrs) else None
                    if pm:
                        rel_t = pm.group(1).replace("\\", "/")
                        t1 = norm(posixpath.join(d, rel_t))
                        t2 = norm(posixpath.join(child_dir, rel_t)) if child_dir != d else None
                        added = False
                        for t in (t1, t2):
                            if t and t in self.files:
                                file_edges.append((is_cfg, "file", t))
                                added = True
                        if not added and t1:
                            file_edges.append((is_cfg, "file", t1))
                    else:
                        file_edges.append((is_cfg, "mod", (child_dir, mod_name)))
            if has_inc:
                for im in INCLUDE_MACRO_RE.finditer(txt):
                    t = norm(posixpath.join(d, im.group(1).replace("\\", "/")))
                    if t:
                        file_edges.append((False, "file", t))
            if file_edges:
                edges[p] = file_edges

        def matches_proven(path: str, p_files: set[str], p_mods: set[tuple[str, str]]) -> bool:
            if path in p_files:
                return True
            if not p_mods:
                return False
            cur = path
            while cur.startswith(prefix):
                dd = posixpath.dirname(cur)
                stem = posixpath.basename(cur)
                mname = stem[:-3] if (cur == path and stem.endswith(".rs")) else stem
                if (dd, mname) in p_mods:
                    return True
                cur = dd
            return False

        proven_files: set[str] = set(inner_cfg) | set(bin_files)
        proven_mods: set[tuple[str, str]] = set()
        ungated_files: set[str] = set()
        while True:
            gated_files: set[str] = set(inner_cfg) | set(bin_files)
            ungated_files = set()
            gated_mods: set[tuple[str, str]] = set()
            ungated_mods: set[tuple[str, str]] = set()
            for p, file_edges in edges.items():
                p_dead = matches_proven(p, proven_files, proven_mods)
                for is_cfg, kind, target in file_edges:
                    if p_dead or is_cfg:
                        if kind == "file":
                            gated_files.add(target)  # type: ignore[arg-type]
                        else:
                            gated_mods.add(target)  # type: ignore[arg-type]
                    else:
                        if kind == "file":
                            ungated_files.add(target)  # type: ignore[arg-type]
                        else:
                            ungated_mods.add(target)  # type: ignore[arg-type]
            new_files = gated_files - ungated_files
            new_mods = gated_mods - ungated_mods
            if new_files == proven_files and new_mods == proven_mods:
                break
            proven_files, proven_mods = new_files, new_mods

        result = (proven_files, proven_mods, ungated_files)
        self._dep_cfg_test[dep_folder] = result
        return result

    def _is_excluded_path(self, target_folder: str, pkg_folder: str, path: str) -> bool:
        """True when Cargo never compiles `path` while testing `target_folder`."""
        prefix = f"{pkg_folder}/" if pkg_folder else ""
        if prefix and not path.startswith(prefix):
            return False
        rel = path[len(prefix):]
        if pkg_folder == target_folder:
            return rel.startswith(TARGET_EXCLUDED_DIRS)
        if rel.startswith(DEP_EXCLUDED_DIRS):
            return True
        src_prefix = f"{pkg_folder}/src/"
        if not path.startswith(src_prefix):
            return False
        proven_files, proven_mods, ungated_files = self._dep_cfg_test_info(pkg_folder)
        if path in proven_files:
            return True
        if self._dep_bin_rel(pkg_folder, rel) and path not in ungated_files:
            return True
        if not proven_mods:
            return False
        cur = path
        while cur.startswith(src_prefix):
            d = posixpath.dirname(cur)
            stem = posixpath.basename(cur)
            mod_name = stem[:-3] if (cur == path and stem.endswith(".rs")) else stem
            if (d, mod_name) in proven_mods:
                return True
            cur = d
        return False

    def _relevant_owned(self, target_folder: str, pkg_folder: str) -> list[str]:
        cache_key = (pkg_folder == target_folder, pkg_folder)
        cached = self._relevant_owned_cache.get(cache_key)
        if cached is not None:
            return cached
        res = [p for p in self.owned[pkg_folder] if not self._is_excluded_path(target_folder, pkg_folder, p)]
        self._relevant_owned_cache[cache_key] = res
        return res

    def exists(self, path: str) -> bool:
        return path in self.files or path in self.dirs or path in self.gone

    def escapes(self, path: str, folder: str) -> list[str]:
        """The tracked paths outside its package's folder that a source names with a literal that climbs out.

        A literal like "../../spec/x.json" resolves against the source's own folder (include_str!) and the package's
        (a path joined to CARGO_MANIFEST_DIR); a bare climb ("../..") is joined with each other literal of the
        file (`.join("../..").join("Resources/x")`). Only a resolved path the tree has counts ("../" in path handling
        code names nothing), and never a folder that holds the package: that is a climb, not a file it reads."""
        oid = self.files[path][1]
        key = f"{oid}:{path}:{folder}"
        cached = self._escapes.get(key)
        if cached is not None:
            return cached
        raw = self.read(path) or b""
        # Any LITERAL match whose value starts with ".." (after optional leading "/") requires b'"..' or b'"/..' in raw.
        if b'"..' not in raw and b'"/..' not in raw:
            self._escapes[key] = []
            return []
        out = set()
        lits: list[tuple[str, int]] = []
        for m in LITERAL.finditer(raw):
            lit = m.group(1).decode("utf-8", "replace")
            if lit.startswith("/.."):
                lit = lit[1:]
            lits.append((lit, m.start()))
        words = [lit for lit, _ in lits if lit and not lit.startswith(("/", "..")) and " " not in lit]
        for base in (posixpath.dirname(path), folder):
            for lit, start in lits:
                if not lit.startswith(".."):
                    continue
                climb = CLIMB.fullmatch(lit) is not None
                if climb and NON_PATH_CLIMB_BEFORE_RE.search(raw[max(0, start - 64):start]):
                    continue
                for tail in (words if climb else [""]):
                    p = norm(posixpath.join(base, lit, tail) if tail else posixpath.join(base, lit))
                    # Its own folder or one around it ("..".join("crates")) names no file of another package.
                    if p and self.exists(p) and not (p == folder or p.startswith(folder + "/")
                                                     or folder.startswith(p + "/")):
                        out.add(p)
        res = sorted(out)
        self._escapes[key] = res
        return res

    def inputs(self, folder: str) -> list[str]:
        """Every tracked path the crate's tests read, as far as the tree shows: see the module's list."""
        paths: set[str] = set()
        prefixes: set[str] = set(self.patches)
        for f in self.closure(folder):
            for path in self._relevant_owned(folder, f):
                paths.add(path)
                if path.endswith(".rs"):
                    prefixes.update(self.escapes(path, f))
        if "" in prefixes:
            return sorted(self.files)
        for prefix in prefixes:
            if prefix in self.files:
                paths.add(prefix)
            paths.update(self.under.get(prefix, ()))
        paths.update(p for p in SHARED if p in self.files)
        return sorted(paths)

    def owner(self, path: str) -> str | None:
        """The deepest package folder that holds a path, tracked or not (a deleted file's old package)."""
        parts = path.split("/")
        for i in range(len(parts) - 1, -1, -1):
            folder = "/".join(parts[:i])
            if folder in self.docs:
                return folder
        return None

    def reaches(self, folder: str, changed: list[str]) -> bool:
        """Whether a changed path is one of the crate's key inputs (`inputs`): a file of a package its closure holds,
        one under a path its sources name with `../`, a [patch] folder or SHARED. A deleted path counts too (its old
        package; a `../` name it no longer resolves to), so a deletion is never a path no crate reads."""
        closure = set(self.closure(folder))
        for p in changed:
            if p in SHARED:
                return True
            own = self.owner(p)
            if own in closure and not self._is_excluded_path(folder, own, p):
                return True
        gone = {p for p in changed if p not in self.files}
        orig_escapes: dict[str, list[str]] | None = None
        if gone:
            gone |= {p.rsplit("/", i)[0] for p in gone for i in range(1, p.count("/") + 1)}
            orig_escapes = self._escapes
            self._escapes = {}
            self.gone = gone
        try:
            prefixes = set(self.patches)
            for f in sorted(closure):
                for path in self._relevant_owned(folder, f):
                    if path.endswith(".rs"):
                        prefixes.update(self.escapes(path, f))
        finally:
            if orig_escapes is not None:
                self.gone = set()
                self._escapes = orig_escapes  # names resolved against deleted paths never pollute normal keys
        if "" in prefixes:
            return True
        return any(p == x or p.startswith(x + "/") for p in changed for x in prefixes)

    def has_lib(self, folder: str) -> bool:
        return "lib" in self.docs[folder] or f"{folder}/src/lib.rs" in self.files

    def test_owner(self, test: str, folders: list[str]) -> list[str]:
        return [f for f in folders if f"{f}/tests/{test}.rs" in self.files or f"{f}/tests/{test}/main.rs" in self.files]

    def _target_srcs(self, folder: str, rel_pkg: str) -> list[str]:
        clean = rel_pkg.replace("\\", "/").removeprefix("./")
        repo_path = norm(posixpath.join(folder, clean))
        rel_ws = (
            repo_path[len(WORKSPACE) + 1:]
            if repo_path and repo_path.startswith(WORKSPACE + "/")
            else None
        )
        return sorted({s for s in (clean, rel_ws) if s})

    def expected_targets(self, folder: str, name: str, flags: list[str], tests: list[str]) -> list[dict]:
        """Exact Cargo test binaries expected for this crate under the given flags/tests."""
        doc = self.docs.get(folder) or {}
        out: list[dict] = []
        if "--lib" in flags and self.has_lib(folder):
            lib = doc.get("lib") if isinstance(doc.get("lib"), dict) else {}
            if lib.get("test", True) is not False:
                lib_name = lib.get("name") if isinstance(lib.get("name"), str) else name
                src_rel = lib.get("path") if isinstance(lib.get("path"), str) else "src/lib.rs"
                out.append({
                    "kind": "unittests",
                    "stem": lib_name.replace("-", "_"),
                    "srcs": self._target_srcs(folder, src_rel),
                })
        if "--bins" in flags:
            explicit_paths: set[str] = set()
            explicit_names: set[str] = set()
            for entry in doc.get("bin") or []:
                if not isinstance(entry, dict) or not isinstance(entry.get("name"), str):
                    continue
                b_name = entry["name"]
                b_path = (
                    entry["path"] if isinstance(entry.get("path"), str) else f"src/bin/{b_name}.rs"
                ).replace("\\", "/").removeprefix("./")
                explicit_paths.add(b_path)
                explicit_names.add(b_name)
                if entry.get("required-features") or entry.get("test", True) is False:
                    continue
                out.append({
                    "kind": "unittests",
                    "stem": b_name.replace("-", "_"),
                    "srcs": self._target_srcs(folder, b_path),
                })
            pkg_table = doc.get("package") if isinstance(doc.get("package"), dict) else {}
            if pkg_table.get("autobins", True) is not False:
                if (
                    f"{folder}/src/main.rs" in self.files
                    and "src/main.rs" not in explicit_paths
                    and name not in explicit_names
                ):
                    out.append({
                        "kind": "unittests",
                        "stem": name.replace("-", "_"),
                        "srcs": self._target_srcs(folder, "src/main.rs"),
                    })
                bin_prefix = f"{folder}/src/bin/"
                for path in sorted(self.owned.get(folder, ())):
                    if not path.startswith(bin_prefix) or not path.endswith(".rs"):
                        continue
                    rel = path[len(folder) + 1:]
                    if rel in explicit_paths:
                        continue
                    sub = path[len(bin_prefix):]
                    if "/" not in sub:
                        b_name = sub[:-3]
                    elif sub.endswith("/main.rs") and sub.count("/") == 1:
                        b_name = sub.split("/", 1)[0]
                    else:
                        continue
                    if b_name in explicit_names:
                        continue
                    out.append({
                        "kind": "unittests",
                        "stem": b_name.replace("-", "_"),
                        "srcs": self._target_srcs(folder, rel),
                    })
        for t in sorted(tests):
            out.append({"kind": "test", "stem": t.replace("-", "_")})
        return out


def parse_args(args: list[str]) -> tuple[list[str], list[str], list[str]] | None:
    """(packages, flags, tests) of the packages script's output, or None for a form it cannot split."""
    packages, flags, tests = [], [], []
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("-p", "--test") and i + 1 < len(args):
            (packages if a == "-p" else tests).append(args[i + 1])
            i += 2
            continue
        if a in ("--lib", "--bins"):
            flags.append(a)
            i += 1
            continue
        return None
    return (packages, flags, tests) if packages else None


def step_doc(env: dict[str, str]) -> dict:
    step = ci_steps.load().steps.get(STEP)
    fields = {} if step is None else {f: getattr(step, f) for f in ci_steps.Step.__dataclass_fields__
                                      if f not in result_key.UNKEYED_FIELDS}
    return {"step": fields, "machine": {v: env.get(v, "") for v in ci_steps.MACHINE_VARS}}


def crate_key(ws: Workspace, folder: str, name: str, flags: list[str], tests: list[str], context: dict) -> str:
    doc = {
        "v": CRATE_KEY_VERSION,
        "crate": name,
        "targets": {"flags": sorted(flags), "tests": sorted(tests)},
        "context": context,
        "files": [[p, *ws.files[p]] for p in ws.inputs(folder)],
    }
    # The one result key's encoding (result_key.digest is this function's old body), so every stored crate key stays.
    return result_key.digest(doc)


def crates(ws: Workspace, args: list[str]) -> list[tuple[str, str, list[str], list[str]]] | None:
    """(name, folder, flags, tests) of each crate the arguments test, or None when they cannot be split."""
    parsed = parse_args(args)
    if parsed is None:
        return None
    packages, flags, tests = parsed
    folders = []
    for name in packages:
        if name not in ws.names:
            return None
        folders.append(ws.names[name])
    owners = {t: ws.test_owner(t, folders) for t in tests}
    if any(not o for o in owners.values()):
        return None  # a test target with no owner it can name: every crate runs
    out = []
    for name, folder in zip(packages, folders):
        own_flags = [f for f in flags if f != "--lib" or ws.has_lib(folder)]
        out.append((name, folder, own_flags, sorted(t for t, o in owners.items() if folder in o)))
    return out


def miss_args(planned: list[tuple[str, str, list[str], list[str]]], args_flags: list[str]) -> list[str]:
    out = []
    for name, *_ in planned:
        out += ["-p", name]
    flags = sorted({f for _n, _f, fl, _t in planned for f in fl if f in args_flags})
    tests = sorted({t for *_x, ts in planned for t in ts})
    return out + flags + [w for t in tests for w in ("--test", t)]


def tree_files(root: Path) -> Files | None:
    listed = ci_steps.tracked_files(root)
    return None if listed is None else {p: (mode, oid) for p, mode, oid in listed}


def disk_reader(root: Path) -> Reader:
    def read(path: str) -> bytes | None:
        try:
            return (root / path).read_bytes()
        except OSError:
            return None
    return read


def unreached(ws: Workspace, planned: list[tuple[str, str, list[str], list[str]]], paths: list[str] | None,
              out=sys.stdout) -> set[str]:
    """The crates no changed path reaches: none of its key inputs changed, so its tests are the base's. Nothing when
    the change is unknown (no CI_PATHS_FILE), touches the pipeline, or names a path of the step's own inputs that no
    package holds (a schema, a step script): those may reach any crate."""
    if paths is None or any(p in ci_steps.PIPELINE_PATHS for p in paths):
        return set()
    step = ci_steps.load().steps.get(STEP)
    if step is None:
        return set()
    loose = sorted(p for p in paths if p not in SHARED and ws.owner(p) is None and ci_steps.routed(step, [p]))
    if loose:
        print(f"crate results: {loose[0]} is an input of the step no package holds; every crate is reached", file=out)
        return set()
    return {name for name, folder, *_ in planned if not ws.reaches(folder, paths)}


def plan(state: Path, args: list[str], env: dict[str, str], root: Path = ROOT, store=None, out=sys.stdout) -> list[str]:
    """The cargo arguments for the crates the change reaches whose keys missed; writes the keys `post` stores."""
    state.write_text("{}", encoding="utf-8")
    store = store if store is not None else ci_steps.StepResults.from_env(env)
    files = tree_files(root)
    try:
        ws = Workspace(files or {}, disk_reader(root))
        planned = crates(ws, args) if files else None
    except ValueError as err:
        print(f"crate results: {err}; every crate runs", file=out)
        return args
    if planned is None:
        print(f"crate results: cannot split {' '.join(args) or 'no arguments'} by crate; every crate runs", file=out)
        return args
    skip = unreached(ws, planned, ci_steps.read_paths(env.get("CI_PATHS_FILE")), out)
    for name in sorted(skip):
        print(f"crate results: {name} not reached: no changed path is one of its inputs (its files, its path "
              f"dependencies', what its sources name outside it, SHARED); its tests do not run", file=out)
    reached = [e for e in planned if e[0] not in skip]
    if skip:
        print(f"crate results: {len(skip)} of {len(planned)} crates not reached by this change", file=out)
    if not reached:
        return []
    if store is None:
        print("crate results: no store here (CI_STEP_RESULTS off, or not a fleet Actions run); every reached crate runs",
              file=out)
        return miss_args(reached, parse_args(args)[1]) if skip else args
    context = step_doc(env)
    keys = {name: crate_key(ws, folder, name, fl, ts, context) for name, folder, fl, ts in reached}
    audit_flags = {entry[0]: ci_steps.audited(keys[entry[0]], env) for entry in reached}
    if hasattr(store, "lookup_many"):
        found = store.lookup_many([(f"crate.{entry[0]}", keys[entry[0]], audit_flags[entry[0]]) for entry in reached])
    else:
        found = {f"crate.{entry[0]}": store.lookup(keys[entry[0]], f"crate.{entry[0]}", audit_flags[entry[0]])
                 for entry in reached}
    runs, audits = [], []
    for entry in reached:
        name = entry[0]
        audit = audit_flags[name]
        hit = found.get(f"crate.{name}")
        if hit and not audit:
            print(f"crate results: {name} reused: its inputs (key {keys[name][:16]}) passed in "
                  f"{hit.get('run_url', '?')}; its tests do not run again", file=out)
            continue
        if hit:
            audits.append(name)
            print(f"crate results: {name} passed under its key before; audited, so it runs anyway", file=out)
        runs.append(entry)
    if store.error:
        print(f"crate results: the store: {store.error}", file=out)
    targets = (
        {name: ws.expected_targets(folder, name, fl, ts) for name, folder, fl, ts in runs}
        if hasattr(ws, "expected_targets") else {}
    )
    state.write_text(json.dumps({"started": time.time(), "audits": audits,
                                 "keys": {e[0]: keys[e[0]] for e in runs},
                                 "targets": targets}), encoding="utf-8")
    print(f"crate results: {len(reached) - len(runs)} of {len(reached)} reached crates reused, {len(runs)} run", file=out)
    return miss_args(runs, parse_args(args)[1]) if runs else []


def parse_cargo_test_log(text: str, targets: dict[str, list[dict]]) -> tuple[set[str], set[str]]:
    """Parse a `cargo test` log fail-closed against each crate's expected targets.

    Returns `(passed_crates, failed_crates)`. A crate is marked passed ONLY when:
    - it has at least one expected target,
    - none of its targets are ambiguous with another planned crate,
    - every expected target ran and emitted `test result: ok.` with `0 failed`, and
    - no target failed/aborted and Cargo reported no `could not compile` error for it.
    """
    unittests_map: dict[tuple[str, str], list[tuple[str, int]]] = {}
    test_map: dict[str, list[tuple[str, int]]] = {}
    stem_to_crates: dict[str, set[str]] = {}
    for crate, tlist in targets.items():
        stem_to_crates.setdefault(crate.replace("-", "_"), set()).add(crate)
        for idx, spec in enumerate(tlist):
            if not isinstance(spec, dict):
                continue
            kind = spec.get("kind")
            stem = str(spec.get("stem") or "").replace("-", "_")
            if not stem:
                continue
            stem_to_crates.setdefault(stem, set()).add(crate)
            if kind == "unittests":
                for src_path in spec.get("srcs") or []:
                    key = (stem, str(src_path).replace("\\", "/").removeprefix("./"))
                    unittests_map.setdefault(key, []).append((crate, idx))
            elif kind == "test":
                test_map.setdefault(stem, []).append((crate, idx))

    passed_ids: set[tuple[str, int]] = set()
    failed_ids: set[tuple[str, int]] = set()
    compile_failed: set[str] = set()
    total_passed_tests = 0
    active_owners: list[tuple[str, int]] | None = None

    def abort_active() -> None:
        nonlocal active_owners
        if active_owners is not None:
            failed_ids.update(active_owners)
            active_owners = None

    for raw_line in text.splitlines():
        line = ANSI_ESCAPE_RE.sub("", raw_line).rstrip("\r")
        cm = COMPILE_ERR_RE.match(line)
        if cm:
            pkg = cm.group(1)
            if pkg in targets:
                compile_failed.add(pkg)
            else:
                compile_failed.update(stem_to_crates.get(pkg.replace("-", "_"), ()))
            continue
        rm = RUNNING_RE.match(line)
        if rm:
            abort_active()
            is_unit = bool(rm.group(1))
            src_path = rm.group(2).replace("\\", "/").removeprefix("./")
            stem = rm.group(3).replace("-", "_")
            owners = unittests_map.get((stem, src_path), []) if is_unit else test_map.get(stem, [])
            active_owners = owners if owners else None
            continue
        if DOC_TESTS_RE.match(line) or CARGO_ABORT_RE.match(line):
            abort_active()
            continue
        tm = TEST_RESULT_RE.match(line)
        if tm:
            outcome, passed_n, failed_n = tm.group(1), int(tm.group(2)), int(tm.group(3))
            total_passed_tests += passed_n
            if active_owners is not None:
                distinct_crates = {c for c, _ in active_owners}
                if outcome == "ok" and failed_n == 0:
                    if len(distinct_crates) == 1:
                        passed_ids.update(active_owners)
                else:
                    failed_ids.update(active_owners)
                active_owners = None
    abort_active()

    passed_crates: set[str] = set()
    failed_crates: set[str] = set()
    for crate, tlist in targets.items():
        if not isinstance(tlist, list) or not tlist:
            continue
        crate_ids = [(crate, i) for i in range(len(tlist))]
        if crate in compile_failed or any(tid in failed_ids for tid in crate_ids):
            failed_crates.add(crate)
            continue
        if total_passed_tests > 0 and all(tid in passed_ids for tid in crate_ids):
            passed_crates.add(crate)
    return passed_crates, failed_crates


def post(
    state: Path,
    env: dict[str, str],
    store=None,
    out=sys.stdout,
    log: Path | None = None,
    status: int | None = None,
) -> int:
    try:
        doc = json.loads(state.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return 0
    keys = doc.get("keys") or {}
    store = store if store is not None else ci_steps.StepResults.from_env(env)
    if not keys or store is None:
        return 0
    audits = set(doc.get("audits") or [])
    each = max(0.0, time.time() - float(doc.get("started") or time.time())) / len(keys)
    partial_mode = status != 0 and (status is not None or log is not None)
    if not partial_mode:
        to_pass = list(keys.keys())
        to_evict: list[str] = []
    else:
        if log is None:
            return 0
        try:
            log_text = log.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return 0
        targets = doc.get("targets") or {}
        if not isinstance(targets, dict) or not targets:
            return 0
        passed_crates, failed_crates = parse_cargo_test_log(log_text, targets)
        to_pass = sorted(c for c in passed_crates if c in keys)
        to_evict = sorted(c for c in failed_crates if c in keys and c in audits)

    posts = [(keys[name], f"crate.{name}", "pass", each, name in audits) for name in to_pass]
    posts += [(keys[name], f"crate.{name}", "fail", each, True) for name in to_evict]
    if posts:
        ci_steps._post_many(store, posts)
    err_note = f"; the store: {store.error}" if getattr(store, "error", "") else ""
    if not partial_mode:
        print(f"crate results: stored a pass for {len(to_pass)} crate(s){err_note}", file=out)
    else:
        print(
            f"crate results: partial run: stored a pass for {len(to_pass)} crate(s), "
            f"evicted {len(to_evict)} audited failure(s){err_note}",
            file=out,
        )
    return 0


# Replay: the hit share crate keys would have had, from git alone.

class GitTree:
    """A commit's tracked files and their contents, read through one `git cat-file --batch`."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.cat = subprocess.Popen(["git", "cat-file", "--batch"], cwd=root, stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, start_new_session=True)
        self.blobs: dict[str, bytes | None] = {}

    def files(self, commit: str) -> Files:
        raw = subprocess.run(["git", "ls-tree", "-r", "-z", "--full-tree", commit], cwd=self.root,
                             capture_output=True, check=True).stdout.decode("utf-8", "surrogateescape")
        out = {}
        for entry in raw.split("\0"):
            if entry:
                meta, _, path = entry.partition("\t")
                mode, _kind, oid = meta.split(" ", 2)
                out[path] = (mode, oid)
        return out

    def blob(self, oid: str) -> bytes | None:
        if oid not in self.blobs:
            self.cat.stdin.write(oid.encode() + b"\n")
            self.cat.stdin.flush()
            header = self.cat.stdout.readline().split()
            if len(header) < 3:
                self.blobs[oid] = None
            else:
                data = self.cat.stdout.read(int(header[2]))
                self.cat.stdout.read(1)
                self.blobs[oid] = data if header[1] == b"blob" else None
        return self.blobs[oid]

    def reader(self, files: Files) -> Reader:
        return lambda path: self.blob(files[path][1]) if path in files else None


def replay(root: Path, commits: int, out=sys.stdout) -> dict:
    """Walks HEAD's first-parent history oldest first: a key seen at an earlier commit is a hit.

    Counts only commits whose change routes the step (it touches the step's inputs), as CI does."""
    table = ci_steps.load()
    step = table.steps[STEP]
    # One git log --first-parent --name-only replaces up to commits * 6 serial `git diff` forks.
    marker = "__CMUX_CRATE_REV__:"
    log_out = subprocess.run(
        ["git", "log", "--first-parent", "-m", f"-n{commits * 6}",
         f"--format={marker}%H", "--name-only", "HEAD"],
        cwd=root, capture_output=True, text=True, check=True,
    ).stdout
    routed = []
    cur_rev: str | None = None
    cur_files: list[str] = []

    def _flush() -> bool:
        if cur_rev is not None and ci_steps.routed(step, cur_files):
            routed.append((cur_rev, list(cur_files)))
            return len(routed) >= commits
        return False

    for line in log_out.splitlines():
        if line.startswith(marker):
            if _flush():
                cur_rev = None
                break
            cur_rev = line[len(marker):].strip()
            cur_files = []
        elif line:
            cur_files.append(line)
    if cur_rev is not None and len(routed) < commits:
        _flush()
    routed.reverse()
    git = GitTree(root)
    context = {"replay": True}
    seen_steps, seen_crates = set(), set()
    step_runs = step_hits = crate_runs = crate_hits = 0
    rows = []
    for rev, changed in routed:
        files = git.files(rev)
        ws = Workspace(files, git.reader(files))
        planned = crates(ws, packages_args(root, rev, files=files, reader=git.reader(files)))
        step_k = hashlib.sha256(json.dumps(sorted([p, *v] for p, v in files.items() if ci_steps.routed(step, [p])))
                                .encode()).hexdigest()
        step_runs += 1
        step_hit = step_k in seen_steps
        step_hits += step_hit
        seen_steps.add(step_k)
        hits = 0
        for name, folder, fl, ts in planned or []:
            k = crate_key(ws, folder, name, fl, ts, context)
            crate_runs += 1
            if k in seen_crates:
                hits += 1
            seen_crates.add(k)
        crate_hits += hits
        rows.append({"commit": rev[:11], "step_hit": step_hit, "crates": len(planned or []), "crate_hits": hits})
        print(f"{rev[:11]} step {'hit ' if step_hit else 'miss'}  crates {hits}/{len(planned or [])} hit", file=out)
    result = {"commits": len(routed), "step_runs": step_runs, "step_hits": step_hits, "crate_runs": crate_runs,
              "crate_hits": crate_hits, "rows": rows}
    print(f"step: {step_hits}/{step_runs} hit; crates: {crate_hits}/{crate_runs} hit "
          f"({100 * crate_hits / max(1, crate_runs):.1f}%)", file=out)
    return result


def packages_args(root: Path, rev: str, *, files: Files | None = None, reader: Reader | None = None) -> list[str]:
    """The packages script's arguments at a past commit, from `git grep` at that commit (the script reads the work
    tree, so replay rebuilds its answer: members by name, --lib --bins for src/, --test NAME for tests/)."""
    listing = subprocess.run(["git", "grep", "-l", "cmux_next_", rev, "--", "cmux-tui/*.rs"], cwd=root,
                             capture_output=True, text=True).stdout.split()
    names, tests, flags = [], set(), set()
    manifest_cache: dict[str, bytes] = {}
    if files is None or reader is None:
        # Batch all candidate Cargo.toml reads in one git cat-file --batch instead of N git show forks.
        cand_folders: list[str] = []
        seen_folders: set[str] = set()
        for entry in listing:
            path = entry.split(":", 1)[1]
            parts = path.split("/")
            for i in range(len(parts) - 1, 0, -1):
                folder = "/".join(parts[:i])
                if folder not in seen_folders:
                    seen_folders.add(folder)
                    cand_folders.append(folder)
        if cand_folders:
            specs = "".join(f"{rev}:{folder}/Cargo.toml\n" for folder in cand_folders).encode()
            proc = subprocess.run(["git", "cat-file", "--batch"], cwd=root, input=specs, capture_output=True)
            out = proc.stdout
            pos = 0
            for folder in cand_folders:
                nl = out.find(b"\n", pos)
                if nl == -1:
                    break
                hdr = out[pos:nl].split()
                pos = nl + 1
                if len(hdr) >= 3 and hdr[1] == b"blob":
                    size = int(hdr[2])
                    manifest_cache[folder] = out[pos:pos + size]
                    pos += size + 1
                else:
                    manifest_cache[folder] = b""
    for entry in listing:
        path = entry.split(":", 1)[1]
        parts = path.split("/")
        for i in range(len(parts) - 1, 0, -1):
            folder = "/".join(parts[:i])
            if folder in manifest_cache:
                raw = manifest_cache[folder]
            elif reader is not None and files is not None:
                raw = reader(f"{folder}/Cargo.toml") or b""
                manifest_cache[folder] = raw
            else:
                raw = b""
            if raw and b"[package]" in raw:
                name = re.search(rb'^name *= *"([^"]*)"', raw, re.M)
                if not name:
                    return ["--workspace"]
                n = name.group(1).decode()
                if n not in names:
                    names.append(n)
                rel = path[len(folder) + 1:]
                if rel.startswith("src/"):
                    flags.update(("--lib", "--bins"))
                elif rel.startswith("tests/"):
                    tests.add(rel.split("/")[1].removesuffix(".rs"))
                break
        else:
            return ["--workspace"]
    out_args = [w for n in sorted(names) for w in ("-p", n)] + sorted(flags)
    return out_args + [w for t in sorted(tests) for w in ("--test", t)]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("plan")
    p.add_argument("state", type=Path)
    p.add_argument("args", nargs=argparse.REMAINDER)
    q = sub.add_parser("post")
    q.add_argument("state", type=Path)
    q.add_argument("--log", type=Path, default=None)
    q.add_argument("--status", type=int, default=None)
    r = sub.add_parser("replay")
    r.add_argument("--commits", type=int, default=20)
    r.add_argument("--json", type=Path)
    a = parser.parse_args(argv)
    env = dict(os.environ)
    if a.command == "plan":
        args = a.args[1:] if a.args[:1] == ["--"] else a.args
        try:
            runs = plan(a.state, args, env, out=sys.stderr)
        except Exception as err:  # a plan that breaks never skips a test: every crate runs
            print(f"crate results: plan failed ({type(err).__name__}: {err}); every crate runs", file=sys.stderr)
            runs = args
        print(" ".join(runs) if runs else REUSED_ALL)
        return 0
    if a.command == "post":
        return post(a.state, env, log=a.log, status=a.status)
    result = replay(ROOT, a.commits)
    if a.json:
        a.json.write_text(json.dumps(result, indent=1), encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
