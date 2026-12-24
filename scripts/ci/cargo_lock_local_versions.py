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

import os
import subprocess
import sys
import tomllib
from pathlib import Path

_FALLBACK_SKIP_DIRS = frozenset(("target", ".git", "node_modules"))


def tracked(root: Path, name: str) -> list[Path]:
    """Tracked files called `name` (git ls-files); every such file under root when root is not a git checkout."""
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", f"*{name}", name],
                             check=True, capture_output=True, text=True).stdout
        return sorted({root / p for p in out.split("\0") if p and Path(p).name == name})
    except (OSError, subprocess.CalledProcessError):
        found: list[Path] = []
        stack = [os.fspath(root)]
        while stack:
            current = stack.pop()
            try:
                with os.scandir(current) as entries:
                    for entry in entries:
                        if entry.name == name and not entry.is_dir(follow_symlinks=False):
                            found.append(Path(entry.path))
                        elif entry.name not in _FALLBACK_SKIP_DIRS and entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
            except OSError:
                continue
        return sorted(found)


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


def manifest_versions(root: Path) -> dict[str, set[str]]:
    """Package name -> the versions the tracked Cargo.toml files of that name declare."""
    cache: dict[Path, dict] = {}
    versions: dict[str, set[str]] = {}
    for manifest in tracked(root, "Cargo.toml"):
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


def stale_entries(root: Path) -> list[str]:
    """One line per lock entry of an in-repo crate whose version no Cargo.toml of that name declares."""
    root = root.resolve()
    versions = manifest_versions(root)
    problems = []
    for lock in tracked(root, "Cargo.lock"):
        for entry in _load(lock).get("package", []):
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
