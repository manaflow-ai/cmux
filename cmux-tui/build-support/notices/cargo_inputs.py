#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Cargo inputs of rust_notices.py: Cargo.lock, cfg() evaluation, manifests and
crate source directories (cargo vendor, CARGO_HOME registry and git checkouts)."""

from __future__ import annotations

import dataclasses
import json
import os
from pathlib import Path
import re
import python_floor  # noqa: F401  first: one clear line under a python3 older than 3.11.4
import tomllib

from notice_model import Key, LockPackage, NoticeError


def read_lock(path: Path) -> dict[Key, LockPackage]:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    raw = data.get("package", [])
    by_name: dict[str, list[dict]] = {}
    for item in raw:
        by_name.setdefault(item["name"], []).append(item)
    packages: dict[Key, LockPackage] = {}
    for item in raw:
        key = Key(item["name"], item["version"])
        deps = []
        for spec in item.get("dependencies", []):
            parts = spec.split(" ")
            candidates = by_name.get(parts[0], [])
            if len(parts) >= 2:
                candidates = [c for c in candidates if c["version"] == parts[1]]
            if len(parts) >= 3:
                source = parts[2].strip("()")
                candidates = [c for c in candidates if c.get("source") == source]
            if len(candidates) != 1:
                raise NoticeError(f"{path}: cannot resolve dependency {spec!r} of {key.name}")
            deps.append(Key(candidates[0]["name"], candidates[0]["version"]))
        packages[key] = LockPackage(key, item.get("source"), item.get("checksum"), deps)
    return packages


# cfg() evaluation (three-valued: True, False, None = unknown) -----------------

TARGETS: dict[str, dict[str, object]] = {}


TARGET_CFG = Path(__file__).resolve().parent / "target_cfg.json"
CFG_KEYS = ("target_arch", "target_os", "target_vendor", "target_env", "target_abi",
            "target_family", "target_pointer_width", "target_endian")


def target_info(triple: str) -> dict[str, object]:
    """The cfg values rustc sets for `triple` (target_cfg.json, generated from
    `rustc --print cfg --target <triple>`; never derived from the name)."""
    table = json.loads(TARGET_CFG.read_text(encoding="utf-8"))["targets"]
    cfg = table.get(triple)
    if cfg is None:
        raise NoticeError(
            f"unsupported --target {triple}: add it to {TARGET_CFG.name} from "
            "`rustc --print cfg --target` on a Testbox"
        )
    info: dict[str, object] = {key: cfg.get(key, "") for key in CFG_KEYS}
    info["flags"] = set(cfg.get("flags", []))
    info["triple"] = triple
    return info


def _tokens(text: str) -> list[str]:
    return re.findall(r'"[^"]*"|[A-Za-z_][A-Za-z0-9_]*|[(),=]', text)


def eval_cfg(text: str, target: dict[str, object]) -> bool | None:
    text = text.strip()
    if not text.startswith("cfg("):
        return text == target["triple"]
    tokens = _tokens(text[4:-1])
    pos = 0

    def parse() -> bool | None:
        nonlocal pos
        word = tokens[pos]
        pos += 1
        if word in ("all", "any", "not") and pos < len(tokens) and tokens[pos] == "(":
            pos += 1
            values = []
            while tokens[pos] != ")":
                values.append(parse())
                if tokens[pos] == ",":
                    pos += 1
            pos += 1
            if word == "not":
                return None if values[0] is None else not values[0]
            if word == "all":
                if any(v is False for v in values):
                    return False
                return None if any(v is None for v in values) else True
            if any(v is True for v in values):
                return True
            return None if any(v is None for v in values) else False
        if pos < len(tokens) and tokens[pos] == "=":
            value = tokens[pos + 1].strip('"')
            pos += 2
            if word in target:
                return target[word] == value
            if word == "target_has_atomic":
                return value in ("8", "16", "32", "64", "ptr")
            return None
        if word in ("unix", "windows"):
            return word in target["flags"]  # type: ignore[operator]
        if word in ("test", "miri", "doc", "doctest", "loom", "fuzzing", "kani"):
            return False
        return None

    return parse()


# Manifests -------------------------------------------------------------------


@dataclasses.dataclass
class Manifest:
    path: Path
    package: dict
    normal: set[str]  # package names linked for the target (cfg not false)
    proc_macro: bool


def _dep_package_name(name: str, spec: object, workspace_deps: dict) -> str:
    if isinstance(spec, dict):
        if spec.get("workspace") is True:
            ws = workspace_deps.get(name, {})
            if isinstance(ws, dict) and "package" in ws:
                return ws["package"]
        if "package" in spec:
            return spec["package"]
    return name


def read_manifest(path: Path, target: dict, workspace: dict | None) -> Manifest:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    workspace_deps = (workspace or {}).get("dependencies", {})
    normal: set[str] = set()
    for name, spec in data.get("dependencies", {}).items():
        normal.add(_dep_package_name(name, spec, workspace_deps))
    for cfg, table in sorted(data.get("target", {}).items()):
        if eval_cfg(cfg, target) is False:
            continue
        for name, spec in table.get("dependencies", {}).items():
            normal.add(_dep_package_name(name, spec, workspace_deps))
    package = dict(data.get("package", {}))
    for field in ("license", "license-file", "repository", "version"):
        value = package.get(field)
        if isinstance(value, dict) and value.get("workspace") is True:
            package[field] = (workspace or {}).get("package", {}).get(field)
    lib = data.get("lib", {})
    proc_macro = bool(lib.get("proc-macro", lib.get("proc_macro", False)))
    return Manifest(path, package, normal, proc_macro)


# Sources ---------------------------------------------------------------------


_SKIP_DIRS = frozenset({"target", ".git", "node_modules"})


def _iter_cargo_tomls(root: Path) -> list[Path]:
    found: list[Path] = []
    stack = [str(root)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in _SKIP_DIRS:
                                stack.append(entry.path)
                        elif name == "Cargo.toml" and entry.is_file(follow_symlinks=True):
                            found.append(Path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort()
    return found


class Sources:
    def __init__(self, dirs: list[Path], workspaces: list[Path]):
        self.dirs = list(dirs)
        cargo_home = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo"))
        self.dirs += sorted((cargo_home / "registry" / "src").glob("*"))
        self.git_dirs = sorted((cargo_home / "git" / "checkouts").glob("*/*"))
        self.path_packages: dict[str, list[tuple[Path, Path]]] = {}
        self.workspace_tables: dict[Path, dict] = {}
        self._git_dir_packages: dict[Path, dict[str, Path]] = {}
        for root in workspaces:
            root_manifest = root / "Cargo.toml"
            ws = tomllib.loads(root_manifest.read_text(encoding="utf-8")).get("workspace")
            self.workspace_tables[root.resolve()] = ws or {}
            for manifest in _iter_cargo_tomls(root):
                try:
                    name = tomllib.loads(manifest.read_text(encoding="utf-8")).get("package", {}).get("name")
                except tomllib.TOMLDecodeError:
                    continue
                if name:
                    self.path_packages.setdefault(name, []).append((manifest.parent, root))
        self._follow_path_dependencies()

    def _follow_path_dependencies(self) -> None:
        """Add the crates that the scanned manifests name by `path = ...` but that live outside every
        --workspace (2026-10-13: the diff sidecar's `cmux-git = { path = "../../cmux-tui/crates/cmux-git" }`
        failed the nightly notices with "0 matching manifests"). Followed transitively; each such crate
        is located with its own enclosing workspace, so `*.workspace = true` fields resolve. A
        dependency that a crate inherits (`name.workspace = true`) is followed too, when its entry
        in the [workspace.dependencies] of that crate's workspace names a path (2026-11-13:
        cmux-git's `cmux-file-lock.workspace = true` failed the same way)."""
        known = {d.resolve() for entries in self.path_packages.values() for d, _ in entries}
        queue = sorted(known)
        while queue:
            crate_dir = queue.pop()
            manifest = crate_dir / "Cargo.toml"
            try:
                data = tomllib.loads(manifest.read_text(encoding="utf-8"))
            except (OSError, tomllib.TOMLDecodeError):
                continue
            tables = [data.get(k, {}) for k in ("dependencies", "dev-dependencies", "build-dependencies")]
            tables += [t.get(k, {}) for t in data.get("target", {}).values() for k in ("dependencies", "build-dependencies")]
            tables.append(data.get("workspace", {}).get("dependencies", {}))
            # Read at the crate's first inherited dependency: a crate that inherits none reads nothing.
            inherited: dict[str, Path] | None = None
            for table in tables:
                for dep_name, spec in table.items():
                    if not isinstance(spec, dict):
                        continue
                    if isinstance(spec.get("path"), str):
                        dep_dir = (crate_dir / spec["path"]).resolve()
                    elif spec.get("workspace") is True:
                        if inherited is None:
                            inherited = self._inherited_path_crates(crate_dir)
                        dep_dir = inherited.get(dep_name)
                    else:
                        dep_dir = None
                    if dep_dir is None or dep_dir in known or not (dep_dir / "Cargo.toml").is_file():
                        continue
                    try:
                        name = tomllib.loads((dep_dir / "Cargo.toml").read_text(encoding="utf-8")).get("package", {}).get("name")
                    except tomllib.TOMLDecodeError:
                        continue
                    known.add(dep_dir)
                    queue.append(dep_dir)
                    if not name:
                        continue
                    root = self._enclosing_workspace(dep_dir) or dep_dir
                    self.path_packages.setdefault(name, []).append((dep_dir, root))

    def _inherited_path_crates(self, crate_dir: Path) -> dict[str, Path]:
        """The path crates that the crate in `crate_dir` can inherit: each entry with a `path` in the
        [workspace.dependencies] of its enclosing workspace. Cargo reads that path from the
        workspace's root, not from the crate."""
        root = self._enclosing_workspace(crate_dir)
        if root is None:
            return {}
        entries = self.workspace_tables.get(root, {}).get("dependencies", {})
        return {
            name: (root / spec["path"]).resolve()
            for name, spec in entries.items()
            if isinstance(spec, dict) and isinstance(spec.get("path"), str)
        }

    def _enclosing_workspace(self, crate_dir: Path) -> Path | None:
        """The nearest ancestor (or the crate itself) whose Cargo.toml has a [workspace] table; it is
        registered so workspace_for() resolves the crate's inherited fields."""
        for parent in [crate_dir, *crate_dir.parents]:
            manifest = parent / "Cargo.toml"
            if not manifest.is_file():
                continue
            try:
                table = tomllib.loads(manifest.read_text(encoding="utf-8")).get("workspace")
            except tomllib.TOMLDecodeError:
                continue
            if table is not None:
                self.workspace_tables.setdefault(parent.resolve(), table)
                return parent.resolve()
        return None

    def workspace_for(self, crate_dir: Path) -> dict | None:
        for root, table in self.workspace_tables.items():
            if crate_dir.resolve().is_relative_to(root):
                return table
        checkout = self.git_checkout_root(crate_dir)
        if checkout is not None:
            for parent in [crate_dir, *crate_dir.parents]:
                manifest = parent / "Cargo.toml"
                if manifest.is_file():
                    table = tomllib.loads(manifest.read_text(encoding="utf-8")).get("workspace")
                    if table is not None:
                        return table
                if parent == checkout:
                    break
        return None

    def git_checkout_root(self, crate_dir: Path) -> Path | None:
        """The checkout directory (CARGO_HOME/git/checkouts/<repo>/<rev>) that holds a git crate."""
        resolved = crate_dir.resolve()
        for base in self.git_dirs:
            if resolved.is_relative_to(base.resolve()):
                return base.resolve()
        return None

    def locate(self, package: LockPackage) -> tuple[Path, Path | None]:
        """(crate directory, workspace root for path packages)."""
        key = package.key
        if package.source is None:
            matches = [
                (d, root)
                for d, root in self.path_packages.get(key.name, [])
                if _manifest_version(d, self) == key.version
            ]
            if len(matches) != 1:
                raise NoticeError(f"path package {key.name} {key.version}: {len(matches)} matching manifests under --workspace")
            return matches[0]
        if package.source.startswith("git+"):
            rev = package.source.rsplit("#", 1)[-1]
            for base in self.git_dirs:
                if not rev.startswith(base.name):
                    continue
                pkg_map = self._git_dir_packages.get(base)
                if pkg_map is None:
                    pkg_map = {}
                    for manifest in _iter_cargo_tomls(base):
                        try:
                            pkg = tomllib.loads(manifest.read_text(encoding="utf-8")).get("package", {})
                        except tomllib.TOMLDecodeError:
                            continue
                        pkg_name = pkg.get("name")
                        if isinstance(pkg_name, str) and pkg_name not in pkg_map:
                            pkg_map[pkg_name] = manifest.parent
                    self._git_dir_packages[base] = pkg_map
                hit = pkg_map.get(key.name)
                if hit is not None:
                    return hit, None
            for base in self.dirs:
                for candidate in (base / f"{key.name}-{key.version}", base / key.name):
                    if (candidate / "Cargo.toml").is_file():
                        return candidate, None
            raise NoticeError(f"git package {key.name} {key.version} ({package.source}) has no source checkout")
        for base in self.dirs:
            for candidate in (base / f"{key.name}-{key.version}", base / key.name):
                manifest = candidate / "Cargo.toml"
                if manifest.is_file() and _manifest_version(candidate, self) == key.version:
                    _check_vendor_checksum(candidate, package)
                    return candidate, None
        raise NoticeError(f"{key.name} {key.version}: no source directory in --sources or CARGO_HOME (run `cargo fetch --locked` or `cargo vendor` where cargo runs)")


def _check_vendor_checksum(crate_dir: Path, package: LockPackage) -> None:
    """A `cargo vendor` directory records the .crate digest; it must be the lock's."""
    record = crate_dir / ".cargo-checksum.json"
    if not record.is_file() or package.checksum is None:
        return
    vendored = json.loads(record.read_text(encoding="utf-8")).get("package")
    if vendored != package.checksum:
        raise NoticeError(f"{package.key.name} {package.key.version}: vendored checksum {vendored} differs from Cargo.lock {package.checksum}")


def _manifest_version(crate_dir: Path, sources: Sources) -> str | None:
    package = tomllib.loads((crate_dir / "Cargo.toml").read_text(encoding="utf-8")).get("package", {})
    version = package.get("version")
    if isinstance(version, dict) and version.get("workspace") is True:
        ws = sources.workspace_for(crate_dir) or {}
        version = ws.get("package", {}).get("version")
    return version


def parse_cargo_tree(path: Path) -> set[Key]:
    keys: set[Key] = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) < 2 or not parts[1].startswith("v"):
            continue
        if "(proc-macro)" in line:
            continue
        keys.add(Key(parts[0], parts[1][1:]))
    return keys


