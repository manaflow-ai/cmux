#!/usr/bin/env python3
"""A Cargo.lock names each of its workspace's own crates at the version that crate's Cargo.toml carries.

Why: #67155 (2026-11-29 12:30Z) bumped cmux-tui/crates/cmux-rd-host to 0.2.11 and left cmux-tui/Cargo.lock at 0.2.10.
Every cargo build with --locked then failed ("cannot update the lock file ... because --locked was passed"): every
cmux-tui tree build (run 46266411209), so no feat-cmux-next commit had a published tree, nightly-next was never moved
and NEXT NIGHTLY did not publish for hours. Nothing on the pull request ran cargo --locked over cmux-tui: those jobs
are Tier A/B in scripts/ci/affected-jobs.json pull_request_skip, so the red showed only after the merge.

cargo itself cannot check this on workflow-start-lint's sparse checkout (its path dependencies reach outside the
workspace, and resolving reads the registry). This reads only the manifests and the lock files, no network and no
build: for each lock, the path packages it lists (a [[package]] with no source) against the [package] version of
the same-named Cargo.toml in the lock's tree (a crate with its own lock, like cmux-rd-host, is still a member of the
outer one). A crate the lock does not list, two crates of one name in the tree, or a manifest outside the lock's tree
is not judged here: cargo judges that on the push.

usage: cargo_lock_members.py [--root DIR] [CHANGED_PATH ...]
  With changed paths (one per argument, or on stdin with -), only the locks whose tree holds one are checked.
  Exit 1 and one ::error per mismatch; 0 otherwise.
"""
from __future__ import annotations

import subprocess
import sys
import tomllib
from pathlib import Path, PurePosixPath


def tracked(root: Path) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", "*Cargo.toml", "*Cargo.lock",
                          "Cargo.toml", "Cargo.lock"],
                         check=True, capture_output=True).stdout.decode()
    return sorted({path for path in out.split("\0") if path})


def under(path: str, directory: str) -> bool:
    """path is in directory's tree ("" is the repository root)."""
    return directory == "" or PurePosixPath(directory) in PurePosixPath(path).parents


def workspace_version(root: Path, manifest: str, lock_dir: str) -> str | None:
    top = root / lock_dir / "Cargo.toml"
    try:
        data = tomllib.loads(top.read_text())
    except (OSError, tomllib.TOMLDecodeError):
        return None
    version = ((data.get("workspace") or {}).get("package") or {}).get("version")
    return version if isinstance(version, str) else None


def manifest_version(root: Path, manifest: str, lock_dir: str) -> tuple[str, str] | None:
    try:
        data = tomllib.loads((root / manifest).read_text())
    except (OSError, tomllib.TOMLDecodeError):
        return None
    package = data.get("package")
    if not isinstance(package, dict) or not isinstance(package.get("name"), str):
        return None
    version = package.get("version", "0.0.0")
    if isinstance(version, dict) and version.get("workspace") is True:
        version = workspace_version(root, manifest, lock_dir)
    if not isinstance(version, str):
        return None
    return package["name"], version


def lock_members(root: Path, lock: str) -> dict[str, list[str]]:
    data = tomllib.loads((root / lock).read_text())
    out: dict[str, list[str]] = {}
    for package in data.get("package") or []:
        if "source" not in package and isinstance(package.get("name"), str):
            out.setdefault(package["name"], []).append(str(package.get("version")))
    return out


def check(root: Path, changed: list[str] | None = None) -> list[str]:
    files = tracked(root)
    locks = [path for path in files if PurePosixPath(path).name == "Cargo.lock"]
    lock_dirs = ["" if str(PurePosixPath(lock).parent) == "." else str(PurePosixPath(lock).parent) for lock in locks]
    wanted = set(lock_dirs) if changed is None else {d for d in lock_dirs if any(under(p, d) for p in changed)}
    manifests = [path for path in files if PurePosixPath(path).name == "Cargo.toml"]
    errors = []
    for lock, directory in zip(locks, lock_dirs):
        if directory not in wanted:
            continue
        try:
            members = lock_members(root, lock)
        except (OSError, tomllib.TOMLDecodeError) as error:
            errors.append(f"{lock}: not a readable lock file ({error})")
            continue
        seen: dict[str, list[str]] = {}
        for manifest in (path for path in manifests if under(path, directory)):
            found = manifest_version(root, manifest, directory)
            if found:
                seen.setdefault(found[0], []).append(f"{found[1]}\0{manifest}")
        for name, entries in sorted(seen.items()):
            if len(entries) != 1 or name not in members:
                continue  # two crates of one name in a tree, or one the lock does not list: cargo judges it
            version, manifest = entries[0].split("\0")
            if version not in members[name]:
                errors.append(f"{lock} names {name} {' or '.join(members[name])}, but {manifest} is {version}: "
                              f"run cargo update -p {name} --offline (or any cargo build without --locked) in "
                              f"{directory or '.'} and commit {lock}")
    return errors


def main(argv: list[str]) -> int:
    root = Path.cwd()
    if argv[:1] == ["--root"]:
        root, argv = Path(argv[1]), argv[2:]
    changed = None
    if argv == ["-"]:
        changed = [line.strip() for line in sys.stdin if line.strip()]
    elif argv:
        changed = argv
    errors = check(root, changed)
    for error in errors:
        print(f"::error title=Cargo.lock out of date::{error}")
    if not errors:
        print("every checked Cargo.lock names its workspace crates at their Cargo.toml versions")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
