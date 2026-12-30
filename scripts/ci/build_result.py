#!/usr/bin/env python3
"""A build leg's stored result: the files a green leg uploaded, reused by a later leg with the same key.

    build_result.py key                                  # print key=<sha256> for $GITHUB_OUTPUT (reads BUILD_RESULT_* env)
    build_result.py pack   --dir D --key K PATH...       # copy PATH (files or directories) into D with a manifest
    build_result.py unpack --dir D --key K [--root R]    # verify D against its manifest, then put every file back

cmux-tui-build-package.yml's `build` job looks up its key right after checkout. A hit puts back the exact bytes a
green run of the same key uploaded and skips every build step; the upload steps then publish those bytes.

The key is a hash of everything the leg's output depends on:
- the job (BUILD_RESULT_JOB, github.job): two jobs never share a result, even with the same tree and no matrix
  to tell them apart;
- the checked-out commit (BUILD_RESULT_COMMIT), except on a test or check leg (input reuse_by_tree) that ships
  nothing: there the source tree (BUILD_RESULT_TREE_KEY, `cmux_tui_tree_key.py key --version v1 HEAD`, the hash of
  every tree and blob a cmux-tui build reads, the key cmux-tui-artifacts.yml publishes under) takes its place, so a
  feat-cmux-next push that touched nothing the build reads reuses the last result. A leg that packages or attests
  npm or PyPI packages keeps the commit even then, and so does a leg with no tree key;
- the workflow's own commit (BUILD_RESULT_WORKFLOW_SHA) only when it is not the checked-out commit: the build
  workflow and every script it runs are tree inputs, so they are keyed already unless another commit's workflow
  builds this checkout;
- the job's inputs (BUILD_RESULT_INPUTS, toJSON(inputs)) minus the ones that only name or keep artifacts or route a cold leg, with the
  checked-out commit written as "<commit>" (version is "0.0.0-r2.sha-<commit>" on every caller);
- the matrix leg (BUILD_RESULT_MATRIX, toJSON(matrix)) and the runner's OS, architecture, environment and image;
- the repository variables compiled into the binaries (BUILD_RESULT_VARS).

A reused binary carries the build identity of the commit that built it, one with this same tree: the manifest
records that commit, `unpack` writes it as the step output `commit` beside `reused_at` (the commit that reused it),
and the identity check after the restore compares the binary against the build commit. Every leg that ships (npm,
PyPI, attestations, the nightly, release and machine channel builds) keeps reuse_by_tree off, so its binaries
always report their own commit. Re-stamping restored bytes is not done: the identity is compiled in (option_env!) and the darwin
binaries are signed, so a patched binary would be bytes no green leg ever built and checked.

Never a false green: a result is stored only by a leg whose every step passed, and unpack places nothing unless the
manifest names this key and every file's sha256 and mode match it, with no file missing or extra. Any mismatch is a
miss and the leg builds.

Test: tests/test_ci_build_result.py.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
from pathlib import Path, PurePosixPath

MANIFEST = "manifest.json"
FILES = "files"
VERSION = 2
# Inputs that name or keep the uploaded artifacts, or only route a cold leg to a warm runner, but never change their
# bytes. The reroute flags differ by caller (feat-cmux-next sets cold_linux_x64_reroute, nightly-next does not), so
# keying them made the nightly rebuild the Linux legs a feat-cmux-next push had just stored for the same commit.
# Detector: tests/test_ci_build_result_routing_inputs.py.
NOT_IN_KEY = frozenset({"artifact_prefix", "retention_days", "cold_darwin_reroute", "cold_linux_x64_reroute"})
# Inputs whose legs publish the commit itself (package names, attestations): their key keeps the commit.
COMMIT_BOUND = ("package_npm", "package_pypi", "attest_packages")
TREE_KEY = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
KEY_ENV = (
    "BUILD_RESULT_JOB", "BUILD_RESULT_VARS", "RUNNER_OS", "RUNNER_ARCH", "RUNNER_ENVIRONMENT", "ImageOS",
    "ImageVersion",
)


def _is_commit(value: str) -> bool:
    return len(value) == 40 and all(c in "0123456789abcdef" for c in value)


def key(env: dict[str, str]) -> str:
    commit = env.get("BUILD_RESULT_COMMIT", "")
    if not _is_commit(commit):
        raise ValueError(f"BUILD_RESULT_COMMIT is not a commit id: {commit!r}")
    inputs = json.loads(env.get("BUILD_RESULT_INPUTS") or "{}")
    tree = env.get("BUILD_RESULT_TREE_KEY", "").strip()
    if not TREE_KEY.fullmatch(tree):
        tree = ""
    workflow = env.get("BUILD_RESULT_WORKFLOW_SHA", "")
    if inputs.get("reuse_by_tree") is not True or any(inputs.get(name) is True for name in COMMIT_BOUND):
        tree = ""
    source = {
        "tree": tree,
        "commit": "" if tree else commit,
        "workflow": "" if workflow == commit else workflow,
    }
    kept = {k: v for k, v in sorted(inputs.items()) if k not in NOT_IN_KEY}
    parts = {name: env.get(name, "") for name in KEY_ENV}
    parts["BUILD_RESULT_INPUTS"] = json.loads(json.dumps(kept).replace(commit, "<commit>"))
    parts["BUILD_RESULT_MATRIX"] = json.loads(env.get("BUILD_RESULT_MATRIX") or "{}")
    blob = json.dumps({"version": VERSION, "source": source, **parts}, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode()).hexdigest()


def _safe(rel: str) -> PurePosixPath:
    path = PurePosixPath(rel)
    if not rel or path.is_absolute() or ".." in path.parts or rel != path.as_posix():
        raise ValueError(f"not a plain relative path: {rel!r}")
    return path


_DEFAULT_COPYFILE = shutil.copyfile
_CHUNK_BYTES = 1 << 20


def _sha256(path: Path) -> str:
    file_digest = getattr(hashlib, "file_digest", None)
    with path.open("rb") as handle:
        if file_digest is not None:
            return file_digest(handle, "sha256").hexdigest()
        digest = hashlib.sha256()
        buf = bytearray(_CHUNK_BYTES)
        mv = memoryview(buf)
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            digest.update(mv[:n])
    return digest.hexdigest()


def _copy_and_sha256(source: Path, dest: Path) -> str:
    if shutil.copyfile is not _DEFAULT_COPYFILE:
        shutil.copyfile(source, dest)
        return _sha256(dest)
    digest = hashlib.sha256()
    buf = bytearray(_CHUNK_BYTES)
    mv = memoryview(buf)
    with source.open("rb") as src, dest.open("wb") as dst:
        while True:
            n = src.readinto(buf)
            if not n:
                break
            chunk = mv[:n]
            dst.write(chunk)
            digest.update(chunk)
    return digest.hexdigest()


def _inside(path: Path, root: Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
    except ValueError:
        return False
    return True


def _walk(root: Path, given: list[str]) -> list[str]:
    out: list[str] = []
    for rel in given:
        safe_rel = _safe(rel)
        path = root / safe_rel
        # A named path that is a symlink into the root is stored as what it points at, under its own name:
        # cargo makes release/<bin>.dSYM a link to deps/<bin>-<hash>.dSYM, and refusing it failed every macOS pack
        # (cmux run 49098429344: "acpmux-standalone.dSYM is a symlink"), so no Mac leg ever stored a result.
        # Links inside a stored directory, and links out of the root, are still refused.
        if path.is_symlink() and not _inside(path, root):
            raise ValueError(f"{rel} is a symlink out of the root")
        if path.is_file():
            out.append(rel)
        elif path.is_dir():
            base_prefix = "" if safe_rel == PurePosixPath(".") else safe_rel.as_posix()
            stack: list[tuple[str, str]] = [(str(path), base_prefix)]
            while stack:
                cur_dir, prefix = stack.pop()
                with os.scandir(cur_dir) as entries:
                    for entry in entries:
                        child_rel = f"{prefix}/{entry.name}" if prefix else entry.name
                        if entry.is_symlink():
                            raise ValueError(f"{child_rel} is a symlink")
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, child_rel))
                        elif entry.is_file(follow_symlinks=False):
                            out.append(child_rel)
        else:
            raise ValueError(f"{rel} does not exist")
    return sorted(set(out))


def pack(directory: Path, result_key: str, paths: list[str], root: Path, env: dict[str, str]) -> dict:
    walked = _walk(root, paths)
    if directory.exists():
        shutil.rmtree(directory)
    if not walked:
        raise ValueError("nothing to store")
    files_root = directory / FILES
    for parent in { (files_root / rel).parent for rel in walked }:
        parent.mkdir(parents=True, exist_ok=True)

    def _pack_one(rel: str) -> tuple[str, dict[str, object]]:
        source, dest = root / rel, files_root / rel
        digest = _copy_and_sha256(source, dest)
        executable = bool(source.stat().st_mode & stat.S_IXUSR)
        dest.chmod(0o755 if executable else 0o644)
        return rel, {"sha256": digest, "executable": executable}

    if len(walked) >= 2 and shutil.copyfile is _DEFAULT_COPYFILE:
        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1, len(walked))) as pool:
            files = dict(pool.map(_pack_one, walked))
    else:
        files = dict(_pack_one(rel) for rel in walked)
    manifest = {
        "version": VERSION, "key": result_key, "files": files,
        "commit": env.get("BUILD_RESULT_COMMIT", ""), "tree": env.get("BUILD_RESULT_TREE_KEY", ""),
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
    items = list(files.items())
    if len(items) >= 2:
        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1, len(items))) as pool:
            digests = list(pool.map(lambda kv: _sha256(directory / FILES / kv[0]), items))
        for (rel, entry), got_sha in zip(items, digests):
            if got_sha != entry.get("sha256"):
                return None, f"{rel} does not match its sha256: the leg builds"
    else:
        for rel, entry in items:
            path = directory / FILES / rel
            if _sha256(path) != entry.get("sha256"):
                return None, f"{rel} does not match its sha256: the leg builds"
    return manifest, (f"Reused the result of {manifest.get('run', '?')} for key {result_key[:16]} "
                      f"(commit {str(manifest.get('commit', ''))[:12]}): {len(files)} files, every sha256 matched.")


def unpack(directory: Path, result_key: str, root: Path) -> tuple[bool, str, str]:
    """(hit, the line that says why, the commit that built the restored bytes)."""
    manifest, line = check(directory, result_key)
    if manifest is None:
        return False, line, ""
    commit = str(manifest.get("commit") or "")
    if not _is_commit(commit):
        return False, "the stored result names no build commit: the leg builds", ""
    items = sorted(manifest["files"].items())
    for parent in {(root / rel).parent for rel, _ in items}:
        parent.mkdir(parents=True, exist_ok=True)

    def _stage_one(item: tuple[str, dict]) -> tuple[str, str, Path]:
        rel, entry = item
        dest = root / rel
        fd, tmp_name = tempfile.mkstemp(dir=dest.parent)
        os.close(fd)
        try:
            got_sha = _copy_and_sha256(directory / FILES / rel, Path(tmp_name))
            os.chmod(tmp_name, 0o755 if entry.get("executable") else 0o644)
            if got_sha != entry["sha256"]:
                os.unlink(tmp_name)
                raise SystemExit(f"{rel} changed while it was put back")
        except BaseException:
            if os.path.exists(tmp_name):
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
            raise
        return rel, tmp_name, dest

    staged: list[tuple[str, str, Path]] = []
    try:
        if len(items) >= 2 and shutil.copyfile is _DEFAULT_COPYFILE:
            with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1, len(items))) as pool:
                staged = list(pool.map(_stage_one, items))
        else:
            for item in items:
                staged.append(_stage_one(item))
        for _rel, tmp_name, dest in staged:
            os.replace(tmp_name, dest)
    except BaseException:
        for _rel, tmp_name, _dest in staged:
            if os.path.exists(tmp_name):
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
        raise
    return True, line, commit


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("key", "pack", "unpack"))
    parser.add_argument("--dir", type=Path)
    parser.add_argument("--key")
    parser.add_argument("--root", type=Path, default=Path("."))
    parser.add_argument("paths", nargs="*")
    # Intermixed: `pack --dir D --key K dist` puts the paths after the options. Plain parse_args on Python before 3.12
    # (the Linux runners' python3) gives "command" and the empty "paths" the word "pack" together and then refuses
    # "dist" as unrecognized, so no Linux leg ever stored a result (job 148474318217, 2026-12-09).
    args = parser.parse_intermixed_args(argv)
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
    hit, line, commit = unpack(args.dir, args.key, args.root)
    reused_at = env.get("BUILD_RESULT_COMMIT", "")
    if hit and reused_at and reused_at != commit:
        line += f" Built at {commit}, reused at {reused_at} (same source tree)."
    print(line)
    output = env.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as out:
            out.write(f"hit={'true' if hit else 'false'}\n")
            if hit:
                out.write(f"commit={commit}\nreused_at={env.get('BUILD_RESULT_COMMIT', '')}\n")
    summary = env.get("GITHUB_STEP_SUMMARY")
    if summary and hit:
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"### Stored build result reused\n\n{line}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
