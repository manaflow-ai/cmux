#!/usr/bin/env python3
"""A build leg's stored result: the files a green leg uploaded, reused by a later leg with the same key.

    build_result.py key                                  # print key=<sha256> for $GITHUB_OUTPUT (reads BUILD_RESULT_* env)
    build_result.py pack   --dir D --key K PATH...       # copy PATH (files or directories) into D with a manifest
    build_result.py unpack --dir D --key K [--root R]    # verify D against its manifest, then put every file back

cmux-tui-build-package.yml's `build` and `cross-build-windows` jobs look up their key right after checkout. A hit puts
back the exact bytes a green run of the same key uploaded and skips every build step; the upload steps then publish
those bytes.

The key is a hash of everything the leg's output depends on:
- the job (BUILD_RESULT_JOB, github.job): two jobs never share a result, even with no matrix to tell them apart;
- the checked-out commit (BUILD_RESULT_COMMIT): the binaries stamp it as their build identity
  (CMUX_TUI_BUILD_COMMIT), so two commits never share a key even when their trees match;
- the workflow's own commit (BUILD_RESULT_WORKFLOW_SHA): the steps that build are part of the definition;
- the job's inputs (BUILD_RESULT_INPUTS, toJSON(inputs)) minus the ones that only name or keep artifacts;
- the matrix leg (BUILD_RESULT_MATRIX, toJSON(matrix)) and the runner's OS, architecture, environment and image;
- the repository variables compiled into the binaries (BUILD_RESULT_VARS).

Never a false green: a result is stored only by a leg whose every step passed, and unpack places nothing unless the
manifest names this key and every file's sha256 and mode match it, with no file missing or extra. Any mismatch is a
miss and the leg builds.

Test: tests/test_ci_build_result.py.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import sys
import tempfile
from pathlib import Path, PurePosixPath

MANIFEST = "manifest.json"
FILES = "files"
VERSION = 1
# Inputs that name or keep the uploaded artifacts but never change their bytes.
NOT_IN_KEY = frozenset({"artifact_prefix", "retention_days"})
KEY_ENV = (
    "BUILD_RESULT_JOB", "BUILD_RESULT_COMMIT", "BUILD_RESULT_WORKFLOW_SHA", "BUILD_RESULT_INPUTS", "BUILD_RESULT_MATRIX",
    "BUILD_RESULT_VARS", "RUNNER_OS", "RUNNER_ARCH", "RUNNER_ENVIRONMENT", "ImageOS", "ImageVersion",
)


def key(env: dict[str, str]) -> str:
    commit = env.get("BUILD_RESULT_COMMIT", "")
    if len(commit) != 40 or any(c not in "0123456789abcdef" for c in commit):
        raise ValueError(f"BUILD_RESULT_COMMIT is not a commit id: {commit!r}")
    inputs = json.loads(env.get("BUILD_RESULT_INPUTS") or "{}")
    parts = {name: env.get(name, "") for name in KEY_ENV}
    parts["BUILD_RESULT_INPUTS"] = {k: v for k, v in sorted(inputs.items()) if k not in NOT_IN_KEY}
    parts["BUILD_RESULT_MATRIX"] = json.loads(env.get("BUILD_RESULT_MATRIX") or "{}")
    blob = json.dumps({"version": VERSION, **parts}, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode()).hexdigest()


def _safe(rel: str) -> PurePosixPath:
    path = PurePosixPath(rel)
    if not rel or path.is_absolute() or ".." in path.parts or rel != path.as_posix():
        raise ValueError(f"not a plain relative path: {rel!r}")
    return path


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _walk(root: Path, given: list[str]) -> list[str]:
    out: list[str] = []
    for rel in given:
        path = root / _safe(rel)
        if path.is_symlink():
            raise ValueError(f"{rel} is a symlink")
        if path.is_file():
            out.append(rel)
        elif path.is_dir():
            for child in sorted(path.rglob("*")):
                if child.is_symlink():
                    raise ValueError(f"{child.relative_to(root)} is a symlink")
                if child.is_file():
                    out.append(child.relative_to(root).as_posix())
        else:
            raise ValueError(f"{rel} does not exist")
    return sorted(set(out))


def pack(directory: Path, result_key: str, paths: list[str], root: Path, env: dict[str, str]) -> dict:
    files = {}
    if directory.exists():
        shutil.rmtree(directory)
    for rel in _walk(root, paths):
        source, dest = root / rel, directory / FILES / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest)
        executable = bool(source.stat().st_mode & stat.S_IXUSR)
        dest.chmod(0o755 if executable else 0o644)
        files[rel] = {"sha256": _sha256(dest), "executable": executable}
    if not files:
        raise ValueError("nothing to store")
    manifest = {
        "version": VERSION, "key": result_key, "files": files,
        "commit": env.get("BUILD_RESULT_COMMIT", ""),
        "run": f"{env.get('GITHUB_SERVER_URL', 'https://github.com')}/{env.get('GITHUB_REPOSITORY', '')}"
               f"/actions/runs/{env.get('GITHUB_RUN_ID', '')}/attempts/{env.get('GITHUB_RUN_ATTEMPT', '1')}",
    }
    (directory / MANIFEST).write_text(json.dumps(manifest, sort_keys=True, indent=1) + "\n", encoding="utf-8")
    return manifest


def check(directory: Path, result_key: str) -> tuple[dict | None, str]:
    """(the manifest when D holds a whole, untouched result for KEY, else None; the line that says why)."""
    try:
        manifest = json.loads((directory / MANIFEST).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None, "no readable stored result: the leg builds"
    if not isinstance(manifest, dict) or manifest.get("version") != VERSION or manifest.get("key") != result_key:
        return None, "the stored result is not for this key: the leg builds"
    files = manifest.get("files")
    if not isinstance(files, dict) or not files:
        return None, "the stored result lists no files: the leg builds"
    try:
        held = set(_walk(directory / FILES, ["."])) if (directory / FILES).is_dir() else set()
        held = {PurePosixPath(p).as_posix() for p in held}
        for rel in files:
            _safe(rel)
    except ValueError as error:
        return None, f"the stored result is malformed ({error}): the leg builds"
    if held != set(files):
        return None, f"the stored files differ from its manifest ({len(held ^ set(files))} differ): the leg builds"
    for rel, entry in files.items():
        path = directory / FILES / rel
        if _sha256(path) != entry.get("sha256"):
            return None, f"{rel} does not match its sha256: the leg builds"
    return manifest, (f"Reused the result of {manifest.get('run', '?')} for key {result_key[:16]} "
                      f"(commit {str(manifest.get('commit', ''))[:12]}): {len(files)} files, every sha256 matched.")


def unpack(directory: Path, result_key: str, root: Path) -> tuple[bool, str]:
    manifest, line = check(directory, result_key)
    if manifest is None:
        return False, line
    for rel, entry in sorted(manifest["files"].items()):
        dest = root / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as tmp:
            pass
        shutil.copyfile(directory / FILES / rel, tmp.name)
        os.chmod(tmp.name, 0o755 if entry.get("executable") else 0o644)
        if _sha256(Path(tmp.name)) != entry["sha256"]:
            os.unlink(tmp.name)
            raise SystemExit(f"{rel} changed while it was put back")
        os.replace(tmp.name, dest)
    return True, line


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("key", "pack", "unpack"))
    parser.add_argument("--dir", type=Path)
    parser.add_argument("--key")
    parser.add_argument("--root", type=Path, default=Path("."))
    parser.add_argument("paths", nargs="*")
    args = parser.parse_args(argv)
    env = dict(os.environ)
    if args.command == "key":
        print(f"key={key(env)}")
        return 0
    if not args.dir or not args.key:
        parser.error("--dir and --key are required")
    if args.command == "pack":
        manifest = pack(args.dir, args.key, args.paths, args.root, env)
        print(f"stored {len(manifest['files'])} files for key {args.key[:16]}")
        return 0
    hit, line = unpack(args.dir, args.key, args.root)
    print(line)
    output = env.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as out:
            out.write(f"hit={'true' if hit else 'false'}\n")
    summary = env.get("GITHUB_STEP_SUMMARY")
    if summary and hit:
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"### Stored build result reused\n\n{line}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
