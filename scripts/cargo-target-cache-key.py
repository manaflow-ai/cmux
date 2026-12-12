#!/usr/bin/env python3
"""Print a relocatable content key for a Cargo target directory."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path


SCHEMA = "cmux-cargo-target-v1"
FLAG_ENV = ("CARGO_ENCODED_RUSTFLAGS", "RUSTFLAGS", "RUSTDOCFLAGS")


def tracked_files(repo: Path, workspace: Path) -> list[Path]:
    prefix = workspace.relative_to(repo).as_posix()
    output = subprocess.check_output(
        ["git", "-C", str(repo), "ls-files", "-z", "--", prefix],
    )
    return [repo / os.fsdecode(name) for name in output.split(b"\0") if name]


def file_digest(path: Path) -> str:
    digest = hashlib.sha256()
    if path.is_symlink():
        digest.update(b"symlink\0")
        digest.update(os.fsencode(os.readlink(path)))
    else:
        digest.update(b"file\0")
        with path.open("rb") as source:
            while chunk := source.read(1024 * 1024):
                digest.update(chunk)
    return digest.hexdigest()


def content_key(
    repo: Path,
    workspace: Path,
    rustc_version: str,
    target: str,
    profile: str,
    features: list[str],
    environment: dict[str, str],
) -> str:
    files = tracked_files(repo, workspace)
    inputs = {
        "schema": SCHEMA,
        "rustc": rustc_version,
        "target": target,
        "profile": profile,
        "features": sorted(set(features)),
        "flags": {name: environment.get(name, "") for name in FLAG_ENV},
        "files": [
            [path.relative_to(workspace).as_posix(), file_digest(path)]
            for path in files
        ],
    }
    encoded = json.dumps(inputs, sort_keys=True, separators=(",", ":")).encode()
    return f"{SCHEMA}-{hashlib.sha256(encoded).hexdigest()}"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--workspace", type=Path, default=Path("cmux-tui"))
    parser.add_argument("--rustc-version")
    parser.add_argument("--target", default="host")
    parser.add_argument("--profile", default="dev")
    parser.add_argument("--feature", action="append", default=[])
    args = parser.parse_args(argv)

    repo = args.repo.resolve()
    workspace = args.workspace
    if not workspace.is_absolute():
        workspace = repo / workspace
    rustc_version = args.rustc_version or subprocess.check_output(
        ["rustc", "--version", "--verbose"], text=True
    ).strip()
    print(content_key(repo, workspace.resolve(), rustc_version, args.target,
                      args.profile, args.feature, dict(os.environ)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
