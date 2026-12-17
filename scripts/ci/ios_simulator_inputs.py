#!/usr/bin/env python3
"""Decide whether the iOS simulator app build is affected by a file list.

The app project owns the local ``ios/CmuxiOS`` package.  Its Package.swift
path dependencies form a transitive closure.  A PR that only edits another
local package still runs the lightweight package lane, while the Xcode app
build can be omitted when no app input is reachable.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_http  # noqa: E402


_PATH_DEPENDENCY = re.compile(r"\.package\(\s*(?:name:\s*\"[^\"]*\"\s*,\s*)?path:\s*\"([^\"]+)\"")
_PROJECT_PACKAGE = re.compile(r"\brelativePath\s*=\s*([^;]+);")
_PACKAGE_ROOTS = ("Packages/", "vendor/")


def _package_dependencies(manifest: Path) -> list[str]:
    text = manifest.read_text(encoding="utf-8")
    # URL dependencies are intentionally ignored. Only local path dependencies
    # can add repository files to the app input closure.
    return _PATH_DEPENDENCY.findall(text)


def package_closure(root: Path) -> frozenset[str]:
    """Return package directories reachable from the Xcode app project."""
    project = root / "ios/cmux-ios.xcodeproj/project.pbxproj"
    text = project.read_text(encoding="utf-8")
    relative_paths = [value.strip().strip('"') for value in _PROJECT_PACKAGE.findall(text)]
    if not relative_paths:
        raise ValueError(f"no local Swift package references in {project}")

    roots: list[str] = []
    for relative in relative_paths:
        candidate = (project.parent.parent / relative).resolve()
        try:
            path = candidate.relative_to(root.resolve()).as_posix()
        except ValueError as error:
            raise ValueError(f"Xcode package path escapes repository: {relative}") from error
        if not (root / path / "Package.swift").is_file():
            raise ValueError(f"missing package manifest: {path}/Package.swift")
        roots.append(path)

    visited: set[str] = set()
    pending = roots[:]
    while pending:
        directory = pending.pop()
        if directory in visited:
            continue
        visited.add(directory)
        manifest = root / directory / "Package.swift"
        for relative in _package_dependencies(manifest):
            candidate = (manifest.parent / relative).resolve()
            try:
                dependency = candidate.relative_to(root.resolve()).as_posix()
            except ValueError as error:
                raise ValueError(f"package dependency escapes repository: {directory} -> {relative}") from error
            if not (root / dependency / "Package.swift").is_file():
                raise ValueError(f"missing package manifest: {dependency}/Package.swift")
            pending.append(dependency)
    return frozenset(visited)


def _under(path: str, directory: str) -> bool:
    return path == directory or path.startswith(directory + "/")


def affected(root: Path, changed: list[str]) -> tuple[bool, str]:
    """Return ``(run, reason)``. Unknown inputs fail open to a build."""
    if not changed:
        return True, "no changed-file list"
    try:
        closure = package_closure(root)
    except (OSError, ValueError) as error:
        return True, f"could not derive package closure: {error}"

    # The Xcode project, app shell, workflow and build helpers are direct app
    # inputs.  A package-only diff is the sole case eligible for narrowing.
    package_only = all(any(_under(path, prefix.rstrip("/")) for prefix in _PACKAGE_ROOTS) for path in changed)
    if not package_only:
        return True, "a direct iOS/Xcode or CI input changed"

    for path in changed:
        if path.endswith("/Package.swift") or path.endswith("/Package.resolved"):
            # A manifest in the closure can add an edge or alter products.
            if any(_under(path, directory) for directory in closure):
                return True, f"dependency manifest changed in closure: {path}"
        if any(_under(path, directory) for directory in closure):
            return True, f"app dependency changed: {path}"

    return False, "all changed packages are outside the Xcode app dependency closure"


_SHA = re.compile(r"[0-9a-f]{40}")


def last_green_sha(runs: list[dict], before_run: int) -> str:
    """The head of the newest successful push run older than ``before_run``, or ``""``.

    A cancelled run (the push group drops pending runs) or a red one does not count, so the
    next push still builds everything that changed since the last tree that passed.
    """
    for run in sorted(runs, key=lambda r: int(r.get("run_number") or 0), reverse=True):
        if int(run.get("id") or 0) == before_run:
            continue
        if run.get("event") != "push" or run.get("conclusion") != "success":
            continue
        sha = str(run.get("head_sha") or "")
        if _SHA.fullmatch(sha):
            return sha
    return ""


def last_green(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="ios_simulator_inputs.py last-green")
    parser.add_argument("--repo", required=True)
    parser.add_argument("--workflow", required=True)
    parser.add_argument("--branch", required=True)
    parser.add_argument("--before-run", type=int, default=0)
    args = parser.parse_args(argv)
    query = urllib.parse.urlencode({"branch": args.branch, "event": "push", "status": "success", "per_page": "20"})
    url = (f"https://api.github.com/repos/{args.repo}/actions/workflows/"
           f"{urllib.parse.quote(args.workflow, safe='')}/runs?{query}")
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    try:
        _, body, _ = gh_http.request(urllib.request.Request(url, headers=headers), 30, raise_errors=True)
        runs = json.loads(body).get("workflow_runs") or []
    except (OSError, ValueError) as error:
        print(f"last-green: {error}", file=sys.stderr)
        return 1
    sha = last_green_sha(runs, args.before_run)
    if not sha:
        print("last-green: no successful push run", file=sys.stderr)
        return 1
    print(sha)
    return 0


def main() -> int:
    if sys.argv[1:2] == ["last-green"]:
        return last_green(sys.argv[2:])
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--changed-files", type=Path, required=True)
    args = parser.parse_args()
    changed = [line.strip().replace("\\", "/") for line in args.changed_files.read_text(encoding="utf-8").splitlines() if line.strip()]
    run, reason = affected(args.root.resolve(), changed)
    print(f"run={str(run).lower()}")
    print(f"reason={reason}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
