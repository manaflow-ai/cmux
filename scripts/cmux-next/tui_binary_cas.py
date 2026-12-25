#!/usr/bin/env python3
"""Per-binary crate-subgraph content-addressed storage (CAS) for cmux-tui artifacts.

Instead of rebuilding every binary whenever any file under ``cmux-tui/`` changes,
this helper computes a deterministic content-addressed key per shipped binary from:

- Its exact transitive workspace + local path crate subgraph (via ``cargo metadata
  --no-deps`` with a pure-Python ``Cargo.toml`` fallback),
- Its exact transitive locked third-party packages from ``Cargo.lock`` (parsed
  offline in pure Python),
- External files embedded via ``include_str!`` / ``include_bytes!`` or crate-specific
  build scripts (for example ``ghostty-next`` only for ``ghostty-vt-sys`` dependents,
  bundled web assets only for ``acpmux`` dependents),
- Rust toolchain, Cargo config, workspace profile/patch/lint tables, target triple,
  LTO/release profile, feature flags, and cross-compilation toolchain stamp.

Subcommands:
    keys         Compute and display per-binary CAS keys (JSON or table).
    probe        Probe R2 (or a local store) in parallel, verify and restore hits.
    install-shim Install a transparent ``cargo`` shim that skips builds on hits.
    cargo-shim   Internal entry point invoked by the installed ``cargo`` shim.
    is-hit       Exit 0 when ``--bin`` is a verified CAS hit in ``--state``, else 1.
    save         Pack and upload cache-missed binaries (and optional ``.dSYM``) to R2.
"""
from __future__ import annotations

import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
from typing import Any

CAS_SCHEMA_VERSION = 1
CAS_KEY_PREFIX = "cmux-tui-bin-cas-v1"
CAS_NAMESPACE = "cmux-tui-bin-cas"
MANIFEST_NAME = "cas-manifest.json"
FILES_DIR = "files"
DEFAULT_R2_PUBLIC_URL = "https://ci-cache-next.cmux.com"
PROBE_WORKERS = 8
SAVE_WORKERS = 6
PROBE_TIMEOUT_SECONDS = 30
SAVE_TIMEOUT_SECONDS = 120
HEX40 = re.compile(r"[0-9a-f]{40}")
INCLUDE_MACRO_RE = re.compile(
    r"""include_(?:str|bytes)!\s*\(\s*(?:concat!\s*\(\s*env!\s*\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*)?"([^"]+)"\s*\)"""
)
SECTION_HEADER_RE = re.compile(r"^\s*\[([^\[\]]+)\]\s*(?:#.*)?$")
ARRAY_TABLE_RE = re.compile(r"^\s*\[\[([^\[\]]+)\]\]\s*(?:#.*)?$")
SKIP_DIR_NAMES = frozenset({"target", ".git", "__pycache__", "node_modules", ".mypy_cache", ".pytest_cache"})


@dataclass(frozen=True)
class BinarySpec:
    binary: str
    package: str
    manifest: str  # repo-relative path to workspace/package Cargo.toml
    targets: tuple[str, ...]  # "darwin", "linux-musl"
    optional_crate_dir: str = ""  # if non-empty, binary is skipped when this repo-rel dir is absent
    stage_alias: str = ""  # e.g. acpmux-standalone -> acpmux


BINARY_SPECS: tuple[BinarySpec, ...] = (
    BinarySpec("cmux-tui", "cmux-tui", "cmux-tui/Cargo.toml", ("darwin", "linux-musl")),
    BinarySpec("cmux-tui-hook", "cmux-tui", "cmux-tui/Cargo.toml", ("darwin", "linux-musl")),
    BinarySpec("cmux-tui-host", "cmux-tui", "cmux-tui/Cargo.toml", ("darwin", "linux-musl")),
    BinarySpec("cmux-holder", "cmux-holder", "cmux-tui/Cargo.toml", ("darwin",)),
    BinarySpec(
        "cmux-launch-preread",
        "cmux-launch-preread",
        "cmux-tui/Cargo.toml",
        ("darwin",),
        optional_crate_dir="cmux-tui/crates/cmux-launch-preread",
    ),
    BinarySpec("cmux-app-host", "cmux-app-host", "cmux-tui/Cargo.toml", ("darwin", "linux-musl")),
    BinarySpec("cmux-browser-host", "cmux-browser-host", "cmux-tui/Cargo.toml", ("darwin",)),
    BinarySpec("cmux-relay", "cmux-relay", "cmux-tui/Cargo.toml", ("darwin", "linux-musl")),
    BinarySpec("chatmux-relay", "chatmux-relay", "cmux-tui/Cargo.toml", ("darwin", "linux-musl")),
    BinarySpec(
        "acpmux-standalone",
        "acpmux-standalone",
        "cmux-tui/Cargo.toml",
        ("darwin", "linux-musl"),
        stage_alias="acpmux",
    ),
    BinarySpec("cmux-cloud", "cmux-cloud", "first-party-apps/cloud/server/Cargo.toml", ("darwin",)),
    BinarySpec(
        "cmux-agent-screen-detection",
        "cmux-agent-screen-detection",
        "cmux-tui/bindings/examples/rust-agent-screen-detection/Cargo.toml",
        ("darwin", "linux-musl"),
    ),
)

SPECS_BY_BINARY: dict[str, BinarySpec] = {s.binary: s for s in BINARY_SPECS}
THIN_LTO_BINARIES = frozenset({"cmux-tui", "cmux-tui-hook", "cmux-tui-host"})


def target_family(target: str) -> str:
    if target.endswith("-apple-darwin"):
        return "darwin"
    if target.endswith("-unknown-linux-musl"):
        return "linux-musl"
    return "other"


def binaries_for_target(
    repo_root: Path,
    target: str,
    lto: str = "fat",
    requested: list[str] | None = None,
) -> list[BinarySpec]:
    if requested:
        specs: list[BinarySpec] = []
        for name in requested:
            if name not in SPECS_BY_BINARY:
                raise ValueError(f"unknown binary {name!r}; expected one of {sorted(SPECS_BY_BINARY)}")
            spec = SPECS_BY_BINARY[name]
            if spec.optional_crate_dir and not (repo_root / spec.optional_crate_dir / "Cargo.toml").is_file():
                continue
            specs.append(spec)
        return specs

    family = target_family(target)
    selected: list[BinarySpec] = []
    for spec in BINARY_SPECS:
        if lto == "thin" and spec.binary not in THIN_LTO_BINARIES:
            continue
        if family != "other" and family not in spec.targets:
            continue
        if spec.optional_crate_dir and not (repo_root / spec.optional_crate_dir / "Cargo.toml").is_file():
            continue
        if not (repo_root / spec.manifest).is_file():
            continue
        selected.append(spec)
    return selected


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _hash_tree_fs(directory: Path) -> str:
    """Deterministic SHA-256 of all files under directory, skipping build artifacts."""
    h = hashlib.sha256()
    h.update(b"dir-v1\n")
    entries: list[tuple[str, os.DirEntry]] = []
    stack = [(os.fspath(directory), "")]
    while stack:
        cur_root, prefix = stack.pop()
        try:
            with os.scandir(cur_root) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in SKIP_DIR_NAMES:
                                stack.append((entry.path, f"{prefix}{name}/"))
                        else:
                            entries.append((f"{prefix}{name}", entry))
                    except OSError:
                        pass
        except OSError:
            pass
    entries.sort(key=lambda item: item[0])
    for rel, entry in entries:
        if entry.is_symlink():
            target_str = os.readlink(entry.path)
            h.update(f"L {rel}\0{target_str}\n".encode("utf-8"))
        else:
            st = entry.stat(follow_symlinks=False)
            if stat.S_ISREG(st.st_mode):
                mode = "x" if (st.st_mode & 0o111) else "f"
                h.update(f"{mode} {rel}\0{_sha256_file(Path(entry.path))}\n".encode("utf-8"))
    return h.hexdigest()


def _extract_workspace_profile_and_patch_sections(cargo_toml: Path) -> str:
    """Extract only build-affecting root Cargo.toml tables (profiles, patches, workspace.lints/package).

    Omits ``[workspace]`` member lists and ``[workspace.dependencies]`` so adding an unrelated
    crate to the workspace does not invalidate unrelated binaries. Per-binary dependency versions
    are captured by each binary's own ``Cargo.toml`` and its transitive ``Cargo.lock`` subgraph.
    """
    if not cargo_toml.is_file():
        return ""
    keep_prefixes = ("profile.", "patch.", "workspace.lints", "workspace.package")
    kept_lines: list[str] = []
    keeping = False
    for raw_line in cargo_toml.read_text(encoding="utf-8", errors="replace").splitlines():
        m = SECTION_HEADER_RE.match(raw_line)
        if m:
            section = m.group(1).strip()
            keeping = section == "profile" or section == "patch" or any(
                section == p or section.startswith(p + ".") or section.startswith(p)
                for p in keep_prefixes
            )
        if keeping:
            kept_lines.append(raw_line)
    return "\n".join(kept_lines) + ("\n" if kept_lines else "")


def _parse_cargo_lock(lock_path: Path) -> dict[str, list[dict[str, Any]]]:
    """Parse Cargo.lock ``[[package]]`` entries offline using Python stdlib only."""
    by_name: dict[str, list[dict[str, Any]]] = {}
    if not lock_path.is_file():
        return by_name
    text = lock_path.read_text(encoding="utf-8", errors="replace")
    current: dict[str, Any] | None = None
    in_deps = False
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line == "[[package]]":
            if current and "name" in current:
                by_name.setdefault(current["name"], []).append(current)
            current = {"dependencies": []}
            in_deps = False
            continue
        if current is None:
            continue
        if line.startswith("[") and line != "[[package]]":
            if "name" in current:
                by_name.setdefault(current["name"], []).append(current)
            current = None
            in_deps = False
            continue
        if in_deps:
            if line.startswith("]"):
                in_deps = False
                continue
            m = re.match(r'^"([^"]+)"', line)
            if m:
                current["dependencies"].append(m.group(1))
            if line.endswith("]"):
                in_deps = False
            continue
        if line.startswith("dependencies = ["):
            rest = line[len("dependencies = ["):].strip()
            if rest.endswith("]"):
                inner = rest[:-1].strip()
                for m in re.finditer(r'"([^"]+)"', inner):
                    current["dependencies"].append(m.group(1))
            else:
                in_deps = True
                for m in re.finditer(r'"([^"]+)"', rest):
                    current["dependencies"].append(m.group(1))
            continue
        m = re.match(r'^(name|version|source|checksum)\s*=\s*"([^"]*)"', line)
        if m:
            current[m.group(1)] = m.group(2)
    if current and "name" in current:
        by_name.setdefault(current["name"], []).append(current)
    return by_name


_LOCK_PARSE_CACHE: dict[Path, tuple[dict[str, list[dict[str, Any]]], dict[tuple[str, str], dict[str, Any]]]] = {}


def _get_parsed_cargo_lock(
    lock_path: Path,
) -> tuple[dict[str, list[dict[str, Any]]], dict[tuple[str, str], dict[str, Any]]]:
    resolved = lock_path.resolve()
    cached = _LOCK_PARSE_CACHE.get(resolved)
    if cached is not None:
        return cached
    by_name = _parse_cargo_lock(resolved)
    by_nv: dict[tuple[str, str], dict[str, Any]] = {}
    for name, entries in by_name.items():
        for entry in entries:
            by_nv[(name, entry.get("version", ""))] = entry
    result = (by_name, by_nv)
    _LOCK_PARSE_CACHE[resolved] = result
    return result


def _transitive_lock_digest(lock_path: Path, root_pkg_names: set[str]) -> str:
    """Hash ONLY the Cargo.lock packages transitively reachable from root_pkg_names."""
    if not lock_path.is_file():
        return "missing"
    by_name, by_nv = _get_parsed_cargo_lock(lock_path)
    if not by_name:
        return _sha256_file(lock_path)

    visited: set[tuple[str, str, str]] = set()
    queue: deque[dict[str, Any]] = deque()
    found_any = False
    for name in sorted(root_pkg_names):
        for entry in by_name.get(name, ()):
            found_any = True
            queue.append(entry)
    if not found_any:
        return _sha256_file(lock_path)

    records: list[tuple[str, str, str, str]] = []
    while queue:
        entry = queue.popleft()
        key = (entry.get("name", ""), entry.get("version", ""), entry.get("source", ""))
        if key in visited:
            continue
        visited.add(key)
        records.append((key[0], key[1], key[2], entry.get("checksum", "")))
        for dep_spec in entry.get("dependencies", ()):
            parts = dep_spec.split()
            dep_name = parts[0]
            dep_ver = parts[1] if len(parts) >= 2 else ""
            if dep_ver and (dep_name, dep_ver) in by_nv:
                queue.append(by_nv[(dep_name, dep_ver)])
            else:
                for cand in by_name.get(dep_name, ()):
                    queue.append(cand)
    records.sort()
    payload = json.dumps(records, separators=(",", ":")).encode("utf-8")
    return _sha256_bytes(payload)


def _parse_cargo_toml_fallback(manifest_path: Path) -> tuple[str | None, list[tuple[str, Path | None]]]:
    """Minimal Cargo.toml parser used only when ``cargo metadata`` is unavailable.

    Returns ``(None, [])`` for virtual workspace manifests without a ``[package]`` section.
    """
    text = manifest_path.read_text(encoding="utf-8", errors="replace")
    pkg_name: str | None = None
    has_package = False
    deps: list[tuple[str, Path | None]] = []
    section = ""
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        am = ARRAY_TABLE_RE.match(line)
        if am:
            section = f"[[{am.group(1).strip()}]]"
            continue
        m = SECTION_HEADER_RE.match(line)
        if m:
            section = m.group(1).strip()
            if section == "package":
                has_package = True
            continue
        if section == "package":
            nm = re.match(r'^name\s*=\s*"([^"]+)"', line)
            if nm:
                pkg_name = nm.group(1)
            continue
        # Only normal and build dependencies (including target-specific ones), never dev-dependencies.
        if section in ("dependencies", "build-dependencies") or (
            section.startswith("target.")
            and (section.endswith(".dependencies") or section.endswith(".build-dependencies"))
        ):
            dm = re.match(r'^([A-Za-z0-9_-]+)\s*=\s*(.+)$', line)
            if dm:
                dep_key, rhs = dm.group(1), dm.group(2)
                pm = re.search(r'package\s*=\s*"([^"]+)"', rhs)
                dep_name = pm.group(1) if pm else dep_key
                path_m = re.search(r'path\s*=\s*"([^"]+)"', rhs)
                dep_path = (manifest_path.parent / path_m.group(1)).resolve() if path_m else None
                deps.append((dep_name, dep_path))
    if not has_package:
        return None, []
    return (pkg_name or manifest_path.parent.name), deps


class RepoHasher:
    """Fast deterministic git-aware content hasher for crates, files, and external inputs."""

    SCOPED_STATUS_PATHS = (
        "cmux-tui",
        "first-party-apps/cloud/server",
        "workers/cmux-vm/cli",
        "webviews",
        "schemas",
        "web/data/model-catalog",
        "scripts/ci",
        "scripts/cmux-next",
        "scripts/ghostty-zig-version.sh",
        ".cargo",
        "ghostty-next",
    )

    def __init__(self, repo_root: Path, use_git: bool = True) -> None:
        self.repo_root = repo_root.resolve()
        self._dir_cache: dict[Path, str] = {}
        self._file_cache: dict[Path, str] = {}
        self._git_dirty_paths: set[str] | None = None
        self._git_tree_cache: dict[str, str] = {}
        self._use_git = False
        if use_git and (self.repo_root / ".git").exists():
            try:
                existing_scopes = [p for p in self.SCOPED_STATUS_PATHS if (self.repo_root / p).exists()]
                cmd = ["git", "-C", str(self.repo_root), "status", "--porcelain", "--untracked-files=normal"]
                if existing_scopes:
                    cmd += ["--", *existing_scopes]
                status = subprocess.run(
                    cmd,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=True,
                )
                dirty: set[str] = set()
                for line in status.stdout.splitlines():
                    if len(line) >= 4:
                        path_part = line[3:].strip()
                        if " -> " in path_part:
                            a, b = path_part.split(" -> ", 1)
                            dirty.add(a.strip('"'))
                            dirty.add(b.strip('"'))
                        else:
                            dirty.add(path_part.strip('"'))
                self._git_dirty_paths = dirty
                self._use_git = True
            except (OSError, subprocess.SubprocessError):
                self._use_git = False

    def _is_clean_rel(self, rel_posix: str) -> bool:
        if not self._use_git or self._git_dirty_paths is None:
            return False
        prefix = rel_posix.rstrip("/") + "/"
        for dirty in self._git_dirty_paths:
            if dirty == rel_posix or dirty.startswith(prefix) or rel_posix.startswith(dirty.rstrip("/") + "/"):
                return False
        return True

    def prefetch_git_objects(self, rel_paths: list[str]) -> None:
        if not self._use_git or not rel_paths:
            return
        clean_paths = sorted({p.rstrip("/") for p in rel_paths if p and self._is_clean_rel(p.rstrip("/"))})
        if not clean_paths:
            return
        # Batch-resolve every clean tree/blob OID in chunks of 400 with one git rev-parse per chunk.
        for start in range(0, len(clean_paths), 400):
            chunk = clean_paths[start : start + 400]
            specs = [f"HEAD:{p}" for p in chunk]
            try:
                proc = subprocess.run(
                    ["git", "-C", str(self.repo_root), "rev-parse", *specs],
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                if proc.returncode == 0:
                    lines = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
                    if len(lines) == len(chunk):
                        for p, oid in zip(chunk, lines):
                            if HEX40.fullmatch(oid):
                                self._git_tree_cache[p] = oid
            except (OSError, subprocess.SubprocessError):
                pass

    def hash_dir(self, directory: Path) -> str:
        resolved = directory.resolve()
        if resolved in self._dir_cache:
            return self._dir_cache[resolved]
        try:
            rel = resolved.relative_to(self.repo_root).as_posix()
        except ValueError:
            rel = ""
        if rel and self._is_clean_rel(rel):
            cached = self._git_tree_cache.get(rel)
            if cached:
                digest = f"git-tree:{cached}"
                self._dir_cache[resolved] = digest
                return digest
            try:
                proc = subprocess.run(
                    ["git", "-C", str(self.repo_root), "rev-parse", f"HEAD:{rel}"],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                if proc.returncode == 0 and HEX40.fullmatch(proc.stdout.strip()):
                    digest = f"git-tree:{proc.stdout.strip()}"
                    self._dir_cache[resolved] = digest
                    return digest
            except (OSError, subprocess.SubprocessError):
                pass
        digest = f"fs:{_hash_tree_fs(resolved)}"
        self._dir_cache[resolved] = digest
        return digest

    def hash_file(self, path: Path) -> str:
        resolved = path.resolve()
        if resolved in self._file_cache:
            return self._file_cache[resolved]
        if not resolved.is_file():
            self._file_cache[resolved] = "missing"
            return "missing"
        try:
            rel = resolved.relative_to(self.repo_root).as_posix()
        except ValueError:
            rel = ""
        if rel and self._is_clean_rel(rel):
            cached = self._git_tree_cache.get(rel)
            if cached:
                digest = f"git-blob:{cached}"
                self._file_cache[resolved] = digest
                return digest
        digest = f"blob:{_sha256_file(resolved)}"
        self._file_cache[resolved] = digest
        return digest

    def hash_gitlink(self, rel_path: str) -> str:
        sub_dir = self.repo_root / rel_path
        if sub_dir.is_dir() and (sub_dir / ".git").exists():
            try:
                proc = subprocess.run(
                    ["git", "-C", str(sub_dir), "rev-parse", "HEAD"],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                if proc.returncode == 0 and HEX40.fullmatch(proc.stdout.strip()):
                    return f"gitlink:{proc.stdout.strip()}"
            except (OSError, subprocess.SubprocessError):
                pass
        if self._use_git:
            try:
                proc = subprocess.run(
                    ["git", "-C", str(self.repo_root), "ls-tree", "HEAD", "--", rel_path],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                parts = proc.stdout.strip().split()
                if proc.returncode == 0 and len(parts) >= 3 and HEX40.fullmatch(parts[2]):
                    return f"gitlink:{parts[2]}"
            except (OSError, subprocess.SubprocessError):
                pass
        if sub_dir.is_dir():
            return self.hash_dir(sub_dir)
        return "missing"


class CrateGraph:
    """Resolves transitive local/workspace crates for any binary across Cargo workspaces."""

    def __init__(self, repo_root: Path, use_cargo_metadata: bool = True) -> None:
        self.repo_root = repo_root.resolve()
        self.use_cargo_metadata = use_cargo_metadata
        self._packages_by_manifest: dict[Path, dict[str, Any]] = {}
        self._packages_by_name: dict[str, dict[str, Any]] = {}
        self._loaded_workspaces: set[Path] = set()

    def _load_workspace(self, manifest_path: Path) -> None:
        resolved = manifest_path.resolve()
        if resolved in self._loaded_workspaces or not resolved.is_file():
            return
        self._loaded_workspaces.add(resolved)

        loaded_via_cargo = False
        if self.use_cargo_metadata and shutil.which("cargo"):
            try:
                proc = subprocess.run(
                    [
                        "cargo",
                        "metadata",
                        "--manifest-path",
                        str(resolved),
                        "--no-deps",
                        "--format-version",
                        "1",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=60,
                    check=True,
                )
                data = json.loads(proc.stdout)
                for pkg in data.get("packages", []):
                    mpath = Path(pkg["manifest_path"]).resolve()
                    deps: list[tuple[str, Path | None]] = []
                    for dep in pkg.get("dependencies", []):
                        if dep.get("kind") not in (None, "build"):
                            continue
                        dep_path_raw = dep.get("path")
                        dep_path = Path(dep_path_raw).resolve() if dep_path_raw else None
                        deps.append((dep["name"], dep_path))
                    rec = {
                        "name": pkg["name"],
                        "manifest_path": mpath,
                        "dir": mpath.parent,
                        "dependencies": deps,
                    }
                    self._packages_by_manifest[mpath] = rec
                    self._packages_by_name.setdefault(pkg["name"], rec)
                loaded_via_cargo = True
            except (OSError, subprocess.SubprocessError, ValueError):
                loaded_via_cargo = False

        if not loaded_via_cargo:
            self._load_workspace_fallback(resolved)

    def _load_workspace_fallback(self, manifest_path: Path) -> None:
        text = manifest_path.read_text(encoding="utf-8", errors="replace")
        if "[workspace]" in text and "members" in text:
            # Scan crates/* and workspace root when cargo is unavailable.
            candidates = [manifest_path]
            for child in sorted(manifest_path.parent.glob("crates/*/Cargo.toml")):
                candidates.append(child.resolve())
            for cand in candidates:
                if cand.is_file():
                    self._load_single_package_fallback(cand)
        else:
            self._load_single_package_fallback(manifest_path)

    def _load_single_package_fallback(self, manifest_path: Path) -> None:
        resolved = manifest_path.resolve()
        if resolved in self._packages_by_manifest or not resolved.is_file():
            return
        name, deps = _parse_cargo_toml_fallback(resolved)
        if name is None:
            return
        rec = {
            "name": name,
            "manifest_path": resolved,
            "dir": resolved.parent,
            "dependencies": deps,
        }
        self._packages_by_manifest[resolved] = rec
        self._packages_by_name.setdefault(name, rec)

    def transitive_crates(self, manifest_rel: str, root_package: str) -> dict[str, Path]:
        """Return ``{crate_name: crate_dir}`` for all transitive local/workspace crates."""
        # Preload primary cmux-tui workspace so cross-workspace path deps resolve full subgraphs.
        main_ws = self.repo_root / "cmux-tui" / "Cargo.toml"
        if main_ws.is_file():
            self._load_workspace(main_ws)
        manifest_path = (self.repo_root / manifest_rel).resolve()
        self._load_workspace(manifest_path)

        start = self._packages_by_name.get(root_package)
        if start is None and manifest_path in self._packages_by_manifest:
            start = self._packages_by_manifest[manifest_path]
        if start is None:
            raise RuntimeError(f"package {root_package!r} not found in {manifest_rel}")

        seen: dict[str, Path] = {}
        queue: deque[dict[str, Any]] = deque([start])
        while queue:
            cur = queue.popleft()
            name = cur["name"]
            if name in seen:
                continue
            seen[name] = cur["dir"]
            for dep_name, dep_path in cur["dependencies"]:
                next_pkg = None
                if dep_path is not None:
                    dep_manifest = (dep_path / "Cargo.toml").resolve()
                    next_pkg = self._packages_by_manifest.get(dep_manifest)
                    if next_pkg is None and dep_manifest.is_file():
                        self._load_single_package_fallback(dep_manifest)
                        next_pkg = self._packages_by_manifest.get(dep_manifest)
                if next_pkg is None:
                    next_pkg = self._packages_by_name.get(dep_name)
                if next_pkg is not None and next_pkg["name"] not in seen:
                    queue.append(next_pkg)
        return dict(sorted(seen.items()))


def _prefetch_external_includes_git(
    repo_root: Path,
    all_crate_dirs: set[Path],
    use_git: bool,
) -> dict[Path, list[Path]] | None:
    """Use one ``git grep`` across the repo to find every include_str!/include_bytes! in <0.3 s."""
    if not use_git or not (repo_root / ".git").exists():
        return None
    resolved_root = repo_root.resolve()
    search_roots = [p for p in ("cmux-tui", "first-party-apps/cloud/server", "workers/cmux-vm/cli") if (resolved_root / p).exists()]
    if not search_roots:
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", str(resolved_root), "grep", "-I", "-l", "-E", r"include_(str|bytes)!", "--", *[f"{s}/*.rs" for s in search_roots], *[f"{s}/**/*.rs" for s in search_roots]],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode not in (0, 1):
        return None

    # Sort crate dirs deepest-first so nested crates match their own crate dir first.
    sorted_crates = sorted((cd.resolve() for cd in all_crate_dirs), key=lambda p: len(p.parts), reverse=True)
    result: dict[Path, set[Path]] = {cd: set() for cd in sorted_crates}
    for rel_rs in proc.stdout.splitlines():
        rel_rs = rel_rs.strip()
        if not rel_rs:
            continue
        rs_path = (resolved_root / rel_rs).resolve()
        owning_crate = None
        for cd in sorted_crates:
            if cd in rs_path.parents:
                owning_crate = cd
                break
        if owning_crate is None:
            continue
        try:
            content = rs_path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for m in INCLUDE_MACRO_RE.finditer(content):
            raw_rel = m.group(1)
            if ".." not in raw_rel and not raw_rel.startswith("/"):
                continue
            for cand in ((rs_path.parent / raw_rel).resolve(), (owning_crate / raw_rel.lstrip("/")).resolve()):
                if not cand.exists():
                    continue
                try:
                    cand.relative_to(resolved_root)
                except ValueError:
                    continue
                if cand != owning_crate and owning_crate not in cand.parents:
                    result[owning_crate].add(cand)
                break
    return {cd: sorted(paths) for cd, paths in result.items()}


def _scan_external_includes_for_crate(resolved_root: Path, crate_dir: Path) -> list[Path]:
    """Return repo paths referenced via include_str!/include_bytes! escaping crate_dir."""
    found: set[Path] = set()
    for cur_root, dirnames, filenames in os.walk(crate_dir, followlinks=False):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIR_NAMES]
        cur_path = Path(cur_root)
        for fname in filenames:
            if not fname.endswith(".rs"):
                continue
            rs_path = cur_path / fname
            try:
                content = rs_path.read_text(encoding="utf-8", errors="ignore")
            except OSError:
                continue
            if "include_str!" not in content and "include_bytes!" not in content:
                continue
            for m in INCLUDE_MACRO_RE.finditer(content):
                raw_rel = m.group(1)
                if ".." not in raw_rel and not raw_rel.startswith("/"):
                    continue
                candidates = [
                    (cur_path / raw_rel).resolve(),
                    (crate_dir / raw_rel.lstrip("/")).resolve(),
                ]
                for cand in candidates:
                    if not cand.exists():
                        continue
                    try:
                        cand.relative_to(resolved_root)
                    except ValueError:
                        continue
                    if cand != crate_dir and crate_dir not in cand.parents:
                        found.add(cand)
                    break
    return sorted(found)


def _scan_external_includes(
    repo_root: Path,
    crate_dirs: dict[str, Path],
    crate_scan_cache: dict[Path, list[Path]] | None = None,
) -> list[Path]:
    """Find repo files embedded via include_str!/include_bytes! outside a binary's crate dirs."""
    resolved_root = repo_root.resolve()
    crate_dir_set = {d.resolve() for d in crate_dirs.values()}
    cache = crate_scan_cache if crate_scan_cache is not None else {}
    external: set[Path] = set()

    for crate_dir in crate_dir_set:
        if crate_dir not in cache:
            cache[crate_dir] = _scan_external_includes_for_crate(resolved_root, crate_dir)
        for cand in cache[crate_dir]:
            inside_crate = any(cand == cd or cd in cand.parents for cd in crate_dir_set)
            if not inside_crate:
                external.add(cand)
    return sorted(external)


def compute_keys(
    *,
    repo_root: Path,
    target: str,
    lto: str = "fat",
    release_profile: str = "nightly",
    dev_profile: bool = False,
    darwin_on_linux: bool = False,
    darwin_cross_key: str = "",
    runner_os: str = "",
    acpmux_features: str = "",
    bundled_assets_dir: str = "",
    server_release_keys: str = "",
    binaries: list[str] | None = None,
    use_cargo_metadata: bool = True,
    use_git: bool = True,
) -> dict[str, dict[str, Any]]:
    """Compute exact per-binary CAS keys and metadata for the target."""
    root = repo_root.resolve()
    specs = binaries_for_target(root, target, lto=lto, requested=binaries)
    graph = CrateGraph(root, use_cargo_metadata=use_cargo_metadata)
    hasher = RepoHasher(root, use_git=use_git)

    # First pass: resolve transitive crate sets and prefetch git tree/blob hashes in one batch.
    crates_per_bin: dict[str, dict[str, Path]] = {}
    all_crate_dirs: set[Path] = set()
    all_rel_paths: list[str] = []
    for spec in specs:
        crates = graph.transitive_crates(spec.manifest, spec.package)
        crates_per_bin[spec.binary] = crates
        for cdir in crates.values():
            resolved_cdir = cdir.resolve()
            all_crate_dirs.add(resolved_cdir)
            try:
                all_rel_paths.append(resolved_cdir.relative_to(root).as_posix())
            except ValueError:
                pass
    # Prefetch external includes once across all crates via a single git grep when in a git repo.
    crate_scan_cache = _prefetch_external_includes_git(root, all_crate_dirs, use_git=hasher._use_git)
    if crate_scan_cache is None:
        crate_scan_cache = {}
    else:
        for ext_paths in crate_scan_cache.values():
            for ep in ext_paths:
                try:
                    all_rel_paths.append(ep.relative_to(root).as_posix())
                except ValueError:
                    pass
    for extra in (
        "webviews",
        "schemas",
        "web/data/model-catalog",
        "scripts/ci/macos-stubs",
        "cmux-tui/rust-toolchain.toml",
        ".cargo/config.toml",
        "cmux-tui/.cargo/config.toml",
        "scripts/ci/cmux-tui-release-profile.sh",
        "scripts/ci/macos-cross.sh",
        "scripts/ci/macos_stubs.py",
        "scripts/ci/macho_weaken.py",
        "scripts/ghostty-zig-version.sh",
        "scripts/ci/acpmux-build-features.sh",
        "scripts/cmux-next/build-agent-pane-web.sh",
        "scripts/ci/tailnet-go.sh",
        "scripts/cmux-next/build-layout-reducer-ffi.sh",
    ):
        if (root / extra).exists():
            all_rel_paths.append(extra)
    hasher.prefetch_git_objects(all_rel_paths)

    # Shared toolchain and build config digests.
    toolchain_digest = hasher.hash_file(root / "cmux-tui" / "rust-toolchain.toml")
    root_cargo_cfg = hasher.hash_file(root / ".cargo" / "config.toml")
    tui_cargo_cfg = hasher.hash_file(root / "cmux-tui" / ".cargo" / "config.toml")
    release_profile_script = hasher.hash_file(root / "scripts" / "ci" / "cmux-tui-release-profile.sh")
    darwin_cross_inputs: dict[str, str] = {}
    if darwin_on_linux:
        darwin_cross_inputs = {
            "key": darwin_cross_key,
            "macos_cross_sh": hasher.hash_file(root / "scripts" / "ci" / "macos-cross.sh"),
            "macos_stubs_py": hasher.hash_file(root / "scripts" / "ci" / "macos_stubs.py"),
            "macho_weaken_py": hasher.hash_file(root / "scripts" / "ci" / "macho_weaken.py"),
            "macos_stubs_dir": (
                hasher.hash_dir(root / "scripts" / "ci" / "macos-stubs")
                if (root / "scripts" / "ci" / "macos-stubs").is_dir()
                else "missing"
            ),
        }

    # Cache per-workspace profile/patch sections and bundled asset digest.
    ws_profile_cache: dict[str, str] = {}
    bundled_assets_digest = ""
    if bundled_assets_dir and Path(bundled_assets_dir).is_dir():
        bundled_assets_digest = f"dir:{_hash_tree_fs(Path(bundled_assets_dir))}"

    effective_runner_os = runner_os or ("Linux" if darwin_on_linux or target.endswith("-musl") else "macOS")
    server_keys_digest = _sha256_bytes(server_release_keys.encode("utf-8")) if server_release_keys else ""

    results: dict[str, dict[str, Any]] = {}
    for spec in specs:
        crates = crates_per_bin[spec.binary]
        crate_hashes = {name: hasher.hash_dir(cdir) for name, cdir in sorted(crates.items())}

        ws_manifest = root / spec.manifest
        if spec.manifest not in ws_profile_cache:
            ws_profile_cache[spec.manifest] = _sha256_bytes(
                _extract_workspace_profile_and_patch_sections(ws_manifest).encode("utf-8")
            )
        lock_path = ws_manifest.parent / "Cargo.lock"
        lock_digest = _transitive_lock_digest(lock_path, set(crates.keys()))

        # External embedded inputs strictly scoped to this binary's transitive crates.
        external_inputs: dict[str, str] = {}
        for ext_path in _scan_external_includes(root, crates, crate_scan_cache):
            rel = ext_path.relative_to(root).as_posix()
            external_inputs[rel] = hasher.hash_dir(ext_path) if ext_path.is_dir() else hasher.hash_file(ext_path)

        if "ghostty-vt-sys" in crates:
            external_inputs["gitlink:ghostty-next"] = hasher.hash_gitlink("ghostty-next")
            external_inputs["scripts/ghostty-zig-version.sh"] = hasher.hash_file(
                root / "scripts" / "ghostty-zig-version.sh"
            )
        if "acpmux" in crates:
            external_inputs["acpmux_features"] = acpmux_features
            external_inputs["scripts/ci/acpmux-build-features.sh"] = hasher.hash_file(
                root / "scripts" / "ci" / "acpmux-build-features.sh"
            )
            if bundled_assets_digest:
                external_inputs["ACPMUX_BUNDLED_APP_ASSETS_DIR"] = bundled_assets_digest
            else:
                for rel_dir in ("webviews", "schemas", "web/data/model-catalog"):
                    p = root / rel_dir
                    if p.is_dir():
                        external_inputs[rel_dir] = hasher.hash_dir(p)
                external_inputs["scripts/cmux-next/build-agent-pane-web.sh"] = hasher.hash_file(
                    root / "scripts" / "cmux-next" / "build-agent-pane-web.sh"
                )
        if "cmux-tailnet" in crates:
            external_inputs["scripts/ci/tailnet-go.sh"] = hasher.hash_file(root / "scripts" / "ci" / "tailnet-go.sh")
        if "cmux-layout-reducer" in crates:
            external_inputs["scripts/cmux-next/build-layout-reducer-ffi.sh"] = hasher.hash_file(
                root / "scripts" / "cmux-next" / "build-layout-reducer-ffi.sh"
            )

        descriptor = {
            "schema": CAS_SCHEMA_VERSION,
            "binary": spec.binary,
            "package": spec.package,
            "manifest": spec.manifest,
            "target": target,
            "lto": lto,
            "release_profile": release_profile,
            "dev_profile": bool(dev_profile),
            "darwin_on_linux": bool(darwin_on_linux),
            "runner_os": effective_runner_os,
            "darwin_cross": darwin_cross_inputs,
            "rust_toolchain": toolchain_digest,
            "root_cargo_config": root_cargo_cfg,
            "tui_cargo_config": tui_cargo_cfg,
            "release_profile_script": release_profile_script,
            "workspace_profiles_patches": ws_profile_cache[spec.manifest],
            "cargo_lock_subgraph": lock_digest,
            "server_release_keys": server_keys_digest if "cmux-tui-core" in crates or "acpmux" in crates else "",
            "crates": crate_hashes,
            "external_inputs": dict(sorted(external_inputs.items())),
        }
        digest = _sha256_bytes(json.dumps(descriptor, sort_keys=True, separators=(",", ":")).encode("utf-8"))
        cas_key = f"{CAS_KEY_PREFIX}-{spec.binary}-{target}-{digest[:32]}"
        results[spec.binary] = {
            "binary": spec.binary,
            "package": spec.package,
            "manifest": spec.manifest,
            "stage_alias": spec.stage_alias,
            "target": target,
            "key": cas_key,
            "digest": digest,
            "crate_count": len(crates),
            "crates": sorted(crates.keys()),
            "external_input_count": len(external_inputs),
        }
    return results


def _safe_rel(rel: str) -> PurePosixPath:
    p = PurePosixPath(rel)
    if not rel or p.is_absolute() or ".." in p.parts:
        raise ValueError(f"unsafe relative path: {rel!r}")
    return p


def _copy_atomic(src: Path, dest: Path, executable: bool) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        shutil.copyfile(src, tmp_path)
        os.chmod(tmp_path, 0o755 if executable else 0o644)
        os.replace(tmp_path, dest)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def pack_binary(
    *,
    pack_dir: Path,
    binary: str,
    target: str,
    cas_key: str,
    binary_path: Path,
    build_commit: str,
    dsym_path: Path | None = None,
) -> dict[str, Any]:
    """Pack one compiled binary (and optional .dSYM directory) with a verified manifest."""
    if not binary_path.is_file():
        raise FileNotFoundError(f"binary not found: {binary_path}")
    if pack_dir.exists():
        shutil.rmtree(pack_dir)
    files_root = pack_dir / FILES_DIR
    files_root.mkdir(parents=True, exist_ok=True)

    files_meta: dict[str, dict[str, Any]] = {}
    bin_rel = f"bin/{binary}"
    bin_dest = files_root / bin_rel
    bin_dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(binary_path, bin_dest)
    os.chmod(bin_dest, 0o755)
    files_meta[bin_rel] = {
        "sha256": _sha256_file(bin_dest),
        "executable": True,
        "size": bin_dest.stat().st_size,
    }

    if dsym_path is not None and dsym_path.is_dir():
        dsym_name = dsym_path.name
        for child in sorted(dsym_path.rglob("*")):
            if child.is_symlink() or not child.is_file():
                continue
            rel = f"dsym/{dsym_name}/{child.relative_to(dsym_path).as_posix()}"
            _safe_rel(rel)
            dest = files_root / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(child, dest)
            is_exec = bool(child.stat().st_mode & 0o111)
            os.chmod(dest, 0o755 if is_exec else 0o644)
            files_meta[rel] = {
                "sha256": _sha256_file(dest),
                "executable": is_exec,
                "size": dest.stat().st_size,
            }

    manifest = {
        "version": CAS_SCHEMA_VERSION,
        "binary": binary,
        "target": target,
        "key": cas_key,
        "build_commit": build_commit,
        "files": files_meta,
    }
    (pack_dir / MANIFEST_NAME).write_text(json.dumps(manifest, sort_keys=True, indent=1) + "\n", encoding="utf-8")
    return manifest


def verify_and_unpack_binary(
    *,
    pack_dir: Path,
    binary: str,
    target: str,
    expected_key: str,
    dest_dir: Path,
) -> dict[str, Any] | None:
    """Fail-closed verification of a restored CAS entry. Returns manifest on valid hit else None."""
    manifest_path = pack_dir / MANIFEST_NAME
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(manifest, dict):
        return None
    if (
        manifest.get("version") != CAS_SCHEMA_VERSION
        or manifest.get("binary") != binary
        or manifest.get("target") != target
        or manifest.get("key") != expected_key
    ):
        return None
    files_meta = manifest.get("files")
    if not isinstance(files_meta, dict) or f"bin/{binary}" not in files_meta:
        return None

    files_root = pack_dir / FILES_DIR
    if not files_root.is_dir():
        return None
    actual_files: set[str] = set()
    for child in sorted(files_root.rglob("*")):
        if child.is_symlink():
            return None
        if child.is_file():
            actual_files.add(child.relative_to(files_root).as_posix())
    if actual_files != set(files_meta.keys()):
        return None

    for rel, meta in sorted(files_meta.items()):
        try:
            _safe_rel(rel)
        except ValueError:
            return None
        src = files_root / rel
        if not src.is_file() or _sha256_file(src) != meta.get("sha256"):
            return None

    # All hashes verified — materialize into dest_dir.
    if dest_dir.exists():
        shutil.rmtree(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    for rel, meta in sorted(files_meta.items()):
        _copy_atomic(files_root / rel, dest_dir / rel, bool(meta.get("executable")))
    return manifest


def _restore_one_from_store(
    *,
    repo_root: Path,
    entry: dict[str, Any],
    work_dir: Path,
    local_store: Path | None,
    r2_public_url: str,
) -> tuple[str, dict[str, Any] | None]:
    binary = entry["binary"]
    cas_key = entry["key"]
    target = entry["target"]
    pack_dir = work_dir / "raw" / binary
    restored_dir = work_dir / "restored" / binary

    if local_store is not None:
        src = local_store / cas_key
        if not src.is_dir():
            return binary, None
        manifest = verify_and_unpack_binary(
            pack_dir=src,
            binary=binary,
            target=target,
            expected_key=cas_key,
            dest_dir=restored_dir,
        )
        if manifest is None:
            return binary, None
    else:
        r2_script = repo_root / "scripts" / "ci" / "r2-cache.sh"
        if not r2_script.is_file():
            return binary, None
        pack_dir.mkdir(parents=True, exist_ok=True)
        env = {
            **os.environ,
            "CI_CACHE_R2_PUBLIC_URL": r2_public_url,
            "CI_CACHE_R2_NAMESPACE": CAS_NAMESPACE,
            "CI_CACHE_R2_FETCH_TIMEOUT_S": str(PROBE_TIMEOUT_SECONDS),
        }
        env.pop("GITHUB_OUTPUT", None)
        try:
            proc = subprocess.run(
                ["bash", str(r2_script), "restore", str(pack_dir), cas_key],
                env=env,
                capture_output=True,
                text=True,
                timeout=PROBE_TIMEOUT_SECONDS + 10,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            return binary, None
        if proc.returncode != 0:
            return binary, None
        manifest = verify_and_unpack_binary(
            pack_dir=pack_dir,
            binary=binary,
            target=target,
            expected_key=cas_key,
            dest_dir=restored_dir,
        )
        shutil.rmtree(pack_dir, ignore_errors=True)
        if manifest is None:
            return binary, None

    bin_file = restored_dir / "bin" / binary
    dsym_root = restored_dir / "dsym"
    dsym_dirs = sorted(p for p in dsym_root.iterdir() if p.is_dir()) if dsym_root.is_dir() else []
    return binary, {
        "binary": binary,
        "key": cas_key,
        "target": target,
        "sha256": manifest["files"][f"bin/{binary}"]["sha256"],
        "build_commit": str(manifest.get("build_commit") or ""),
        "restored_bin": str(bin_file),
        "restored_dsym": str(dsym_dirs[0]) if dsym_dirs else "",
        "stage_alias": entry.get("stage_alias", ""),
    }


def _place_hit_into_target_dir(hit: dict[str, Any], target_dir: Path, target: str) -> None:
    release_dir = target_dir / target / "release"
    release_dir.mkdir(parents=True, exist_ok=True)
    src_bin = Path(hit["restored_bin"])
    _copy_atomic(src_bin, release_dir / hit["binary"], executable=True)
    alias = hit.get("stage_alias")
    if alias:
        _copy_atomic(src_bin, release_dir / alias, executable=True)
    dsym_src = hit.get("restored_dsym")
    if dsym_src and Path(dsym_src).is_dir():
        dsym_dest = release_dir / Path(dsym_src).name
        if dsym_dest.exists():
            shutil.rmtree(dsym_dest)
        shutil.copytree(dsym_src, dsym_dest)


def probe_cas(
    *,
    repo_root: Path,
    target: str,
    state_file: Path,
    cas_dir: Path,
    target_dir: Path,
    lto: str = "fat",
    release_profile: str = "nightly",
    dev_profile: bool = False,
    darwin_on_linux: bool = False,
    darwin_cross_key: str = "",
    runner_os: str = "",
    acpmux_features: str = "",
    bundled_assets_dir: str = "",
    server_release_keys: str = "",
    binaries: list[str] | None = None,
    local_store: Path | None = None,
    r2_public_url: str = DEFAULT_R2_PUBLIC_URL,
    use_cargo_metadata: bool = True,
    use_git: bool = True,
) -> dict[str, Any]:
    keys_info = compute_keys(
        repo_root=repo_root,
        target=target,
        lto=lto,
        release_profile=release_profile,
        dev_profile=dev_profile,
        darwin_on_linux=darwin_on_linux,
        darwin_cross_key=darwin_cross_key,
        runner_os=runner_os,
        acpmux_features=acpmux_features,
        bundled_assets_dir=bundled_assets_dir,
        server_release_keys=server_release_keys,
        binaries=binaries,
        use_cargo_metadata=use_cargo_metadata,
        use_git=use_git,
    )
    cas_dir.mkdir(parents=True, exist_ok=True)
    hits: dict[str, dict[str, Any]] = {}
    with ThreadPoolExecutor(max_workers=min(PROBE_WORKERS, max(1, len(keys_info)))) as pool:
        futures = [
            pool.submit(
                _restore_one_from_store,
                repo_root=repo_root,
                entry=entry,
                work_dir=cas_dir,
                local_store=local_store,
                r2_public_url=r2_public_url,
            )
            for entry in keys_info.values()
        ]
        for fut in as_completed(futures):
            binary, hit_data = fut.result()
            if hit_data is not None:
                hits[binary] = hit_data
                _place_hit_into_target_dir(hit_data, target_dir, target)

    misses = [name for name in keys_info if name not in hits]
    state = {
        "schema": CAS_SCHEMA_VERSION,
        "target": target,
        "lto": lto,
        "release_profile": release_profile,
        "keys": {name: info["key"] for name, info in keys_info.items()},
        "crate_counts": {name: info["crate_count"] for name, info in keys_info.items()},
        "hits": hits,
        "misses": misses,
    }
    state_file.parent.mkdir(parents=True, exist_ok=True)
    state_file.write_text(json.dumps(state, sort_keys=True, indent=2) + "\n", encoding="utf-8")
    return state


def _save_one_to_store(
    *,
    repo_root: Path,
    binary: str,
    target: str,
    cas_key: str,
    binary_path: Path,
    dsym_path: Path | None,
    build_commit: str,
    work_dir: Path,
    local_store: Path | None,
) -> tuple[str, bool, str]:
    pack_dir = work_dir / "pack" / binary
    try:
        pack_binary(
            pack_dir=pack_dir,
            binary=binary,
            target=target,
            cas_key=cas_key,
            binary_path=binary_path,
            build_commit=build_commit,
            dsym_path=dsym_path,
        )
    except Exception as exc:
        return binary, False, f"pack failed: {exc}"

    if local_store is not None:
        dest = local_store / cas_key
        dest.parent.mkdir(parents=True, exist_ok=True)
        if not dest.exists():
            tmp_dest = dest.parent / f".{cas_key}.tmp.{os.getpid()}"
            if tmp_dest.exists():
                shutil.rmtree(tmp_dest)
            shutil.copytree(pack_dir, tmp_dest)
            try:
                os.replace(tmp_dest, dest)
            except OSError:
                shutil.rmtree(tmp_dest, ignore_errors=True)
        shutil.rmtree(pack_dir, ignore_errors=True)
        return binary, True, "saved (local)"

    r2_script = repo_root / "scripts" / "ci" / "r2-cache.sh"
    if not r2_script.is_file():
        shutil.rmtree(pack_dir, ignore_errors=True)
        return binary, False, "r2-cache.sh missing"
    env = {
        **os.environ,
        "CI_CACHE_R2_NAMESPACE": CAS_NAMESPACE,
    }
    env.pop("GITHUB_OUTPUT", None)
    try:
        proc = subprocess.run(
            ["bash", str(r2_script), "save", str(pack_dir), cas_key],
            env=env,
            capture_output=True,
            text=True,
            timeout=SAVE_TIMEOUT_SECONDS,
            check=False,
        )
        ok = proc.returncode == 0
        msg = (proc.stdout.strip() or proc.stderr.strip() or f"exit {proc.returncode}").splitlines()[-1]
    except (OSError, subprocess.SubprocessError) as exc:
        ok = False
        msg = str(exc)
    finally:
        shutil.rmtree(pack_dir, ignore_errors=True)
    return binary, ok, msg


def save_cas(
    *,
    repo_root: Path,
    state_file: Path,
    target_dir: Path,
    build_commit: str,
    work_dir: Path,
    local_store: Path | None = None,
) -> dict[str, Any]:
    state = json.loads(state_file.read_text(encoding="utf-8"))
    target = state["target"]
    misses = list(state.get("misses", ()))
    keys = state.get("keys", {})
    release_dir = target_dir / target / "release"

    to_save: list[tuple[str, str, Path, Path | None]] = []
    for binary in misses:
        cas_key = keys.get(binary)
        if not cas_key:
            continue
        bin_path = release_dir / binary
        if not bin_path.is_file():
            continue
        dsym_cand = release_dir / f"{binary}.dSYM"
        dsym_path = dsym_cand if dsym_cand.is_dir() else None
        to_save.append((binary, cas_key, bin_path, dsym_path))

    saved: list[str] = []
    failed: dict[str, str] = {}
    with ThreadPoolExecutor(max_workers=min(SAVE_WORKERS, max(1, len(to_save)))) as pool:
        futures = [
            pool.submit(
                _save_one_to_store,
                repo_root=repo_root,
                binary=binary,
                target=target,
                cas_key=cas_key,
                binary_path=bin_path,
                dsym_path=dsym_path,
                build_commit=build_commit,
                work_dir=work_dir,
                local_store=local_store,
            )
            for binary, cas_key, bin_path, dsym_path in to_save
        ]
        for fut in as_completed(futures):
            binary, ok, msg = fut.result()
            if ok:
                saved.append(binary)
            else:
                failed[binary] = msg
    return {"saved": sorted(saved), "failed": failed, "skipped_hits": sorted(state.get("hits", {}).keys())}


def parse_cargo_build_invocation(argv: list[str]) -> tuple[str | None, list[str], bool]:
    """Extract (target, binary_names, is_release_build) from cargo arguments."""
    if not argv:
        return None, [], False
    idx = 0
    # Skip optional rustup toolchain selector (+1.95.0)
    if argv[idx].startswith("+"):
        idx += 1
    if idx >= len(argv):
        return None, [], False
    subcmd = argv[idx]
    if subcmd not in ("build", "zigbuild"):
        return None, [], False
    idx += 1

    target: str | None = None
    is_release = False
    bins: list[str] = []
    packages: list[str] = []
    manifest_path = ""

    while idx < len(argv):
        arg = argv[idx]
        if arg == "--":
            break
        if arg == "--release":
            is_release = True
        elif arg == "--target" and idx + 1 < len(argv):
            target = argv[idx + 1]
            idx += 1
        elif arg.startswith("--target="):
            target = arg.split("=", 1)[1]
        elif arg == "--bin" and idx + 1 < len(argv):
            bins.append(argv[idx + 1])
            idx += 1
        elif arg.startswith("--bin="):
            bins.append(arg.split("=", 1)[1])
        elif arg in ("-p", "--package") and idx + 1 < len(argv):
            packages.append(argv[idx + 1])
            idx += 1
        elif arg.startswith("--package="):
            packages.append(arg.split("=", 1)[1])
        elif arg == "--manifest-path" and idx + 1 < len(argv):
            manifest_path = argv[idx + 1]
            idx += 1
        elif arg.startswith("--manifest-path="):
            manifest_path = arg.split("=", 1)[1]
        idx += 1

    if not is_release or not target:
        return target, [], False

    if bins:
        return target, bins, True
    if manifest_path.endswith("rust-agent-screen-detection/Cargo.toml"):
        return target, ["cmux-agent-screen-detection"], True
    if len(packages) == 1 and packages[0] in SPECS_BY_BINARY and packages[0] != "cmux-tui":
        return target, [packages[0]], True
    return target, [], True


def run_cargo_shim(real_cargo: str, state_file: Path, cargo_args: list[str]) -> int:
    target, bins, is_release_build = parse_cargo_build_invocation(cargo_args)
    if is_release_build and target and bins and state_file.is_file():
        try:
            state = json.loads(state_file.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            state = None
        if isinstance(state, dict) and state.get("target") == target:
            hits = state.get("hits") or {}
            if all(b in hits and Path(hits[b]["restored_bin"]).is_file() for b in bins):
                eff_target_dir = Path(os.environ.get("CARGO_TARGET_DIR") or (Path.cwd() / "target"))
                for b in bins:
                    _place_hit_into_target_dir(hits[b], eff_target_dir, target)
                keys_short = ", ".join(f"{b}={hits[b]['key'][-12:]}" for b in bins)
                print(
                    f"[tui-binary-cas] HIT ({keys_short}) -> restored in {eff_target_dir / target / 'release'}; "
                    f"skipped cargo {cargo_args[0]}",
                    flush=True,
                )
                return 0
    os.execv(real_cargo, [real_cargo, *cargo_args])
    return 127


def install_shim(script_path: Path, state_file: Path, shim_dir: Path, real_cargo: str | None = None) -> Path:
    resolved_cargo = real_cargo or shutil.which("cargo")
    if not resolved_cargo:
        raise RuntimeError("cargo not found on PATH")
    shim_dir.mkdir(parents=True, exist_ok=True)
    shim_path = shim_dir / "cargo"
    py = sys.executable or "python3"
    shim_path.write_text(
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        f"exec {shlex.quote(py)} {shlex.quote(str(script_path.resolve()))} cargo-shim "
        f"--real-cargo {shlex.quote(resolved_cargo)} --state {shlex.quote(str(state_file.resolve()))} -- \"$@\"\n",
        encoding="utf-8",
    )
    shim_path.chmod(0o755)
    return shim_path


def _add_key_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--target", required=True)
    parser.add_argument("--lto", default=os.environ.get("LTO", "fat"))
    parser.add_argument("--release-profile", default=os.environ.get("RELEASE_PROFILE", "nightly"))
    parser.add_argument("--dev-profile", action="store_true", default=os.environ.get("DEV_PROFILE") == "true")
    parser.add_argument("--darwin-on-linux", action="store_true", default=os.environ.get("DARWIN_ON_LINUX") == "true")
    parser.add_argument("--darwin-cross-key", default=os.environ.get("DARWIN_CROSS_KEY", ""))
    parser.add_argument("--runner-os", default=os.environ.get("RUNNER_OS", ""))
    parser.add_argument("--acpmux-features", default=os.environ.get("ACPMUX_FEATURES", ""))
    parser.add_argument("--bundled-assets-dir", default=os.environ.get("ACPMUX_BUNDLED_APP_ASSETS_DIR", ""))
    parser.add_argument("--server-release-keys", default=os.environ.get("CMUX_SERVER_RELEASE_KEYS", ""))
    parser.add_argument("--bin", action="append", dest="binaries", default=None)
    parser.add_argument("--no-cargo-metadata", action="store_true")
    parser.add_argument("--no-git", action="store_true")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_keys = sub.add_parser("keys", help="Compute deterministic per-binary CAS keys")
    _add_key_args(p_keys)
    p_keys.add_argument("--json", action="store_true", dest="as_json")

    p_probe = sub.add_parser("probe", help="Probe R2/local CAS and restore cache hits")
    _add_key_args(p_probe)
    p_probe.add_argument("--state", required=True, type=Path)
    p_probe.add_argument("--cas-dir", required=True, type=Path)
    p_probe.add_argument("--target-dir", type=Path, default=None)
    p_probe.add_argument("--shim-dir", type=Path, default=None)
    p_probe.add_argument("--real-cargo", default=None)
    p_probe.add_argument("--local-store", type=Path, default=None)
    p_probe.add_argument("--r2-public-url", default=os.environ.get("CI_CACHE_R2_PUBLIC_URL", DEFAULT_R2_PUBLIC_URL))
    p_probe.add_argument("--json", action="store_true", dest="as_json")

    p_shim = sub.add_parser("install-shim", help="Install cargo shim for CAS hit skipping")
    p_shim.add_argument("--state", required=True, type=Path)
    p_shim.add_argument("--shim-dir", required=True, type=Path)
    p_shim.add_argument("--real-cargo", default=None)

    p_run_shim = sub.add_parser("cargo-shim", help="Run cargo or skip on verified CAS hit")
    p_run_shim.add_argument("--real-cargo", required=True)
    p_run_shim.add_argument("--state", required=True, type=Path)
    p_run_shim.add_argument("cargo_args", nargs=argparse.REMAINDER)

    p_hit = sub.add_parser("is-hit", help="Exit 0 if --bin is a verified CAS hit")
    p_hit.add_argument("--state", required=True, type=Path)
    p_hit.add_argument("--bin", required=True, dest="binary")

    p_restore_into = sub.add_parser("restore-into", help="Copy one verified CAS hit into target-dir")
    p_restore_into.add_argument("--state", required=True, type=Path)
    p_restore_into.add_argument("--bin", required=True, dest="binary")
    p_restore_into.add_argument("--target-dir", required=True, type=Path)

    p_save = sub.add_parser("save", help="Save newly built (cache-missed) binaries to R2/local CAS")
    p_save.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    p_save.add_argument("--state", required=True, type=Path)
    p_save.add_argument("--target-dir", type=Path, default=None)
    p_save.add_argument("--build-commit", default="")
    p_save.add_argument("--work-dir", type=Path, default=None)
    p_save.add_argument("--local-store", type=Path, default=None)
    p_save.add_argument("--json", action="store_true", dest="as_json")

    args = parser.parse_args(argv)

    if args.cmd == "keys":
        result = compute_keys(
            repo_root=args.repo_root,
            target=args.target,
            lto=args.lto,
            release_profile=args.release_profile,
            dev_profile=args.dev_profile,
            darwin_on_linux=args.darwin_on_linux,
            darwin_cross_key=args.darwin_cross_key,
            runner_os=args.runner_os,
            acpmux_features=args.acpmux_features,
            bundled_assets_dir=args.bundled_assets_dir,
            server_release_keys=args.server_release_keys,
            binaries=args.binaries,
            use_cargo_metadata=not args.no_cargo_metadata,
            use_git=not args.no_git,
        )
        if args.as_json:
            print(json.dumps(result, indent=2, sort_keys=True))
        else:
            for name, info in result.items():
                print(f"{name:30s} crates={info['crate_count']:3d} key={info['key']}")
        return 0

    if args.cmd == "probe":
        target_dir = args.target_dir or (args.repo_root / "cmux-tui" / "target")
        state = probe_cas(
            repo_root=args.repo_root,
            target=args.target,
            state_file=args.state,
            cas_dir=args.cas_dir,
            target_dir=target_dir,
            lto=args.lto,
            release_profile=args.release_profile,
            dev_profile=args.dev_profile,
            darwin_on_linux=args.darwin_on_linux,
            darwin_cross_key=args.darwin_cross_key,
            runner_os=args.runner_os,
            acpmux_features=args.acpmux_features,
            bundled_assets_dir=args.bundled_assets_dir,
            server_release_keys=args.server_release_keys,
            binaries=args.binaries,
            local_store=args.local_store,
            r2_public_url=args.r2_public_url,
            use_cargo_metadata=not args.no_cargo_metadata,
            use_git=not args.no_git,
        )
        shim_dir_str = ""
        if args.shim_dir is not None and state["hits"]:
            try:
                install_shim(Path(__file__), args.state, args.shim_dir, real_cargo=args.real_cargo)
                shim_dir_str = str(args.shim_dir.resolve())
            except RuntimeError:
                shim_dir_str = ""

        hit_names = sorted(state["hits"].keys())
        miss_names = state["misses"]
        total = len(state["keys"])
        all_hit = total > 0 and len(miss_names) == 0
        cmux_tui_commit = ""
        if "cmux-tui" in state["hits"]:
            cmux_tui_commit = state["hits"]["cmux-tui"].get("build_commit", "")

        summary_line = (
            f"Per-binary CAS ({args.target}): {len(hit_names)}/{total} hits "
            f"(reused: {', '.join(hit_names) or 'none'}; building: {', '.join(miss_names) or 'none'})"
        )
        if args.as_json:
            print(json.dumps(state, indent=2, sort_keys=True))
        else:
            print(summary_line)

        gh_output = os.environ.get("GITHUB_OUTPUT")
        if gh_output:
            with open(gh_output, "a", encoding="utf-8") as fh:
                fh.write(f"hits={' '.join(hit_names)}\n")
                fh.write(f"misses={' '.join(miss_names)}\n")
                fh.write(f"hit_count={len(hit_names)}\n")
                fh.write(f"total_count={total}\n")
                fh.write(f"all_hit={'true' if all_hit else 'false'}\n")
                fh.write(f"state={args.state.resolve()}\n")
                fh.write(f"shim_dir={shim_dir_str}\n")
                fh.write(f"cmux_tui_build_commit={cmux_tui_commit}\n")
        gh_summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if gh_summary:
            with open(gh_summary, "a", encoding="utf-8") as fh:
                fh.write(f"### Per-binary CAS ({args.target})\n\n{summary_line}\n\n")
        return 0

    if args.cmd == "install-shim":
        path = install_shim(Path(__file__), args.state, args.shim_dir, real_cargo=args.real_cargo)
        print(f"installed cargo shim at {path}")
        return 0

    if args.cmd == "cargo-shim":
        cargo_args = list(args.cargo_args)
        if cargo_args and cargo_args[0] == "--":
            cargo_args = cargo_args[1:]
        return run_cargo_shim(args.real_cargo, args.state, cargo_args)

    if args.cmd == "is-hit":
        if not args.state.is_file():
            return 1
        try:
            state = json.loads(args.state.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return 1
        hits = state.get("hits") or {}
        hit = hits.get(args.binary)
        return 0 if (isinstance(hit, dict) and Path(hit.get("restored_bin", "")).is_file()) else 1

    if args.cmd == "restore-into":
        state = json.loads(args.state.read_text(encoding="utf-8"))
        hit = (state.get("hits") or {}).get(args.binary)
        if not isinstance(hit, dict) or not Path(hit.get("restored_bin", "")).is_file():
            return 1
        _place_hit_into_target_dir(hit, args.target_dir, state["target"])
        return 0

    if args.cmd == "save":
        target_dir = args.target_dir or (args.repo_root / "cmux-tui" / "target")
        work_dir = args.work_dir or Path(tempfile.mkdtemp(prefix="tui-bin-cas-save-"))
        commit = args.build_commit
        if not commit:
            try:
                commit = subprocess.check_output(
                    ["git", "-C", str(args.repo_root), "rev-parse", "HEAD"],
                    text=True,
                    stderr=subprocess.DEVNULL,
                ).strip()
            except (OSError, subprocess.SubprocessError):
                commit = ""
        res = save_cas(
            repo_root=args.repo_root,
            state_file=args.state,
            target_dir=target_dir,
            build_commit=commit,
            work_dir=work_dir,
            local_store=args.local_store,
        )
        if args.as_json:
            print(json.dumps(res, indent=2, sort_keys=True))
        else:
            print(
                f"Per-binary CAS save: saved={len(res['saved'])} ({', '.join(res['saved']) or 'none'}) "
                f"failed={len(res['failed'])} reused_hits={len(res['skipped_hits'])}"
            )
            for b, err in res["failed"].items():
                print(f"  warning: failed to save {b}: {err}", file=sys.stderr)
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
