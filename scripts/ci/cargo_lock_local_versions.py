#!/usr/bin/env python3
"""Every tracked Cargo.lock records each in-repo crate at the version its Cargo.toml says.

A crate can sit in more than one lock file: cmux-rd-host is excluded from the cmux-tui workspace and keeps its own
Cargo.lock, but a cmux-tui member depends on it by path, so cmux-tui/Cargo.lock lists it too. #67155 bumped
cmux-rd-host to 0.2.11 and moved only the crate's own lock; every `cargo ... --locked` in the cmux-tui workspace then
stopped with "cannot update the lock file ... because --locked was passed" (feat-cmux-next's "cas/1 replay (RFD 0166)
/ Build cas-replay once", 2026-11-29). The pull request's own cargo jobs built only the excluded crate, so none saw it.

This reads every tracked Cargo.lock and, for each package with no `source` (a path crate of this repo), checks that
some tracked Cargo.toml of that name has that version (`version.workspace = true` resolved from the nearest
`[workspace.package]`). No cargo, no network.

Run: python3 scripts/ci/cargo_lock_local_versions.py [ROOT]   (exit 1 and one line per stale entry)
Test: tests/test_cargo_lock_local_versions.py
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import subprocess
import sys
import tomllib
from pathlib import Path

_FALLBACK_SKIP_DIRS = frozenset(("target", ".git", "node_modules"))


def _tracked_many(root: Path, names: tuple[str, ...]) -> dict[str, list[Path]]:
    """Tracked files matching any filename in `names` in a single `git ls-files` or `os.scandir` walk."""
    wanted = set(names)
    try:
        patterns: list[str] = []
        for name in names:
            patterns.extend((f"*{name}", name))
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", *patterns],
                             check=True, capture_output=True, text=True).stdout
        buckets: dict[str, set[Path]] = {name: set() for name in names}
        for rel in out.split("\0"):
            if not rel:
                continue
            base = rel.rsplit("/", 1)[-1]
            if base in wanted:
                buckets[base].add(root / rel)
        return {name: sorted(paths) for name, paths in buckets.items()}
    except (OSError, subprocess.CalledProcessError):
        buckets_list: dict[str, list[Path]] = {name: [] for name in names}
        stack = [os.fspath(root)]
        while stack:
            current = stack.pop()
            try:
                with os.scandir(current) as entries:
                    for entry in entries:
                        if entry.name in wanted and not entry.is_dir(follow_symlinks=False):
                            buckets_list[entry.name].append(Path(entry.path))
                        elif entry.name not in _FALLBACK_SKIP_DIRS and entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
            except OSError:
                continue
        return {name: sorted(paths) for name, paths in buckets_list.items()}


def tracked(root: Path, name: str) -> list[Path]:
    """Tracked files called `name` (git ls-files); every such file under root when root is not a git checkout."""
    return _tracked_many(root, (name,))[name]


def _load(path: Path) -> dict:
    try:
        return tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return {}


def _workspace_version(root: Path, manifest: Path, cache: dict[Path, dict]) -> str | None:
    """`[workspace.package].version` of the nearest workspace root at or above the manifest's directory."""
    directory = manifest.parent
    while True:
        candidate = directory / "Cargo.toml"
        if candidate.is_file():
            data = cache.setdefault(candidate, _load(candidate))
            workspace = data.get("workspace")
            if isinstance(workspace, dict):
                version = (workspace.get("package") or {}).get("version")
                return version if isinstance(version, str) else None
        if directory == root or directory.parent == directory:
            return None
        directory = directory.parent


def _load_many(paths: list[Path]) -> dict[Path, dict]:
    if len(paths) > 4:
        with ThreadPoolExecutor(max_workers=min(8, len(paths))) as pool:
            return dict(zip(paths, pool.map(_load, paths)))
    return {path: _load(path) for path in paths}


def _manifest_versions_from(root: Path, manifests: list[Path], cache: dict[Path, dict]) -> dict[str, set[str]]:
    versions: dict[str, set[str]] = {}
    for manifest in manifests:
        data = cache.get(manifest)
        if data is None:
            data = cache.setdefault(manifest, _load(manifest))
        package = data.get("package")
        if not isinstance(package, dict) or not isinstance(package.get("name"), str):
            continue
        version = package.get("version", "0.0.0")  # cargo's default when a package names none
        if isinstance(version, dict) and version.get("workspace") is True:
            version = _workspace_version(root, manifest, cache)
        if isinstance(version, str):
            versions.setdefault(package["name"], set()).add(version)
    return versions


def manifest_versions(root: Path) -> dict[str, set[str]]:
    """Package name -> the versions the tracked Cargo.toml files of that name declare."""
    manifests = tracked(root, "Cargo.toml")
    return _manifest_versions_from(root, manifests, _load_many(manifests))


def stale_entries(root: Path) -> list[str]:
    """One line per lock entry of an in-repo crate whose version no Cargo.toml of that name declares."""
    root = root.resolve()
    found = _tracked_many(root, ("Cargo.toml", "Cargo.lock"))
    manifests, locks = found["Cargo.toml"], found["Cargo.lock"]
    all_files = manifests + locks
    loaded = _load_many(all_files)
    versions = _manifest_versions_from(root, manifests, loaded)
    problems = []
    for lock in locks:
        for entry in loaded.get(lock, {}).get("package", []):
            name, version = entry.get("name"), entry.get("version")
            if "source" in entry or name not in versions or version in versions[name]:
                continue
            want = ", ".join(sorted(versions[name]))
            problems.append(f"{lock.relative_to(root)}: {name} {version}, but its Cargo.toml says {want}; "
                            f"run `cargo update -p {name} --offline` in {lock.parent.relative_to(root)}")
    return problems


def main(argv: list[str]) -> int:
    root = Path(argv[1]) if len(argv) > 1 else Path(__file__).resolve().parents[2]
    problems = stale_entries(root)
    for line in problems:
        print(f"::error::{line}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
