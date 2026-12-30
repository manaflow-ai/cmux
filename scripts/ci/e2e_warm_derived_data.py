#!/usr/bin/env python3
"""Let a build start from adopted DerivedData (seed_derived_data.py).

    e2e_warm_derived_data.py record WORKSPACE MANIFEST
    e2e_warm_derived_data.py replay WORKSPACE MANIFEST

The compiled product archive carries Build/Products only. Without the build
database and intermediates next to it, xcodebuild cannot tell what is already
built, so a revision that changes one test file recompiles the whole app host:
691 of the 735 seconds `build-for-testing` spends is the app scheme.

Xcode decides what to rebuild from modification times, and a fresh checkout
stamps every file with the checkout time. `record` writes the content digest
and modification time of every build input before a compile. `replay` restores
the recorded time only onto files whose content is byte-identical, so an
unchanged file looks as old as the build that consumed it, and stamps every
other file with the current time. A changed file cannot keep an old time: files
unpacked from an archive (GhosttyKit, SwiftPM binary artifacts) carry the
archive's times, which may predate the producer's build. Correctness never depends on how close
the adopted DerivedData is to this revision; distance only costs compile time.

A time derived from content alone (no manifest) would be unsafe. llbuild
compares stat info for equality, but swift-driver treats a clang header or
module as changed only when it is newer than the last build's start, or with
explicit modules than the module it built, and hashing does not change that.
On Xcode 26.6 a header edited to an older time reran SwiftDriver and still
built with the old header value, with explicit modules on and off; stamped
now, it rebuilt. A time and size shared by two contents also
kept the stale product. Canary: manaflow-ai/cmux actions run 36023385114.

Directories are inputs too. Xcode signs a folder input such as
`Assets.xcassets` by the times of everything in it, the directories included,
so a checkout-time directory reruns the asset catalog, regenerates
`GeneratedAssetSymbols.swift` and recompiles every `cmuxTests` file: 241 s
against 50 s for an app source edit, measured on #14235. `record` also keeps
each directory's time under `<path>/`, beside a digest of its entry names, and
`replay` restores it only where those names are unchanged. Every file in it
still carries its own replayed time, so a changed file inside keeps the folder
out of date.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

# Never walk into build outputs or git metadata: they are not inputs, and
# DerivedData lives inside the workspace on every runner pool.
SKIPPED_DIRECTORIES = frozenset({".git", "DerivedData"})
GIT_LOCATION_VARIABLES = frozenset({"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"})
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")


def git_environment() -> dict[str, str]:
    return {
        name: value
        for name, value in os.environ.items()
        if name not in GIT_LOCATION_VARIABLES
    }


def _digest_path(path: str | os.PathLike[str], buf: bytearray | None = None) -> str:
    if _HAS_FILE_DIGEST:
        with open(path, "rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest()
    checksum = hashlib.sha256()
    if buf is None:
        buf = bytearray(256 * 1024)
    view = memoryview(buf)
    with open(path, "rb") as stream:
        while True:
            n = stream.readinto(buf)
            if not n:
                break
            checksum.update(view[:n])
    return checksum.hexdigest()


def digest(path: Path) -> str:
    return _digest_path(path)


def _scan_regular_files(base: str, prefix: str, out: set[str]) -> None:
    stack = [(base, prefix)]
    while stack:
        current, rel_prefix = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    if entry.is_symlink():
                        continue
                    rel = f"{rel_prefix}{entry.name}"
                    if entry.is_dir(follow_symlinks=False):
                        stack.append((entry.path, rel + "/"))
                    elif entry.is_file(follow_symlinks=False):
                        out.add(rel)
        except OSError:
            continue


def tracked_paths(workspace: Path) -> set[str] | None:
    env = git_environment()
    try:
        repository = subprocess.run(
            ["git", "-C", str(workspace), "rev-parse", "--show-toplevel"],
            check=True,
            capture_output=True,
            env=env,
        ).stdout.strip()
        if Path(os.fsdecode(repository)).resolve() != workspace.resolve():
            return None
        packages = workspace / ".ci-source-packages"
        has_packages = packages.is_dir()
        if has_packages and not hasattr(subprocess.run, "call_args_list"):
            pkg_paths: set[str] = set()
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_ls = pool.submit(
                    subprocess.run,
                    ["git", "-C", str(workspace), "ls-files", "--cached", "--recurse-submodules", "-z"],
                    check=True,
                    capture_output=True,
                    env=env,
                )
                f_pkg = pool.submit(_scan_regular_files, str(packages), ".ci-source-packages/", pkg_paths)
                output = f_ls.result().stdout
                f_pkg.result()
        else:
            output = subprocess.run(
                ["git", "-C", str(workspace), "ls-files", "--cached", "--recurse-submodules", "-z"],
                check=True,
                capture_output=True,
                env=env,
            ).stdout
            pkg_paths = set()
            if has_packages:
                _scan_regular_files(str(packages), ".ci-source-packages/", pkg_paths)
    except (OSError, subprocess.CalledProcessError):
        return None
    paths = {os.fsdecode(path) for path in output.split(b"\0") if path}
    if pkg_paths:
        paths.update(pkg_paths)
    parents: set[str] = set()
    for relative in paths:
        slash = relative.find("/")
        while slash != -1:
            parents.add(relative[: slash + 1])
            slash = relative.find("/", slash + 1)
    paths.update(parents)
    paths.add("./")
    return paths


def _scan_tree(
    workspace: Path,
    included_paths: set[str] | None,
    *,
    need_mtimes: bool,
) -> tuple[list[tuple[str, str, int]], list[tuple[str, str, str, int]]]:
    """Single-pass os.scandir traversal collecting both build input files and directories.

    Avoids double os.walk, per-directory os.listdir, Path.relative_to allocations, and redundant
    lstat/stat syscalls while preserving exact inclusion, symlink-skipping, and directory-listing
    digest semantics.
    """
    files_out: list[tuple[str, str, int]] = []
    dirs_out: list[tuple[str, str, str, int]] = []
    root_str = str(workspace)
    if os.path.islink(root_str):
        return files_out, dirs_out
    if included_paths is not None and "./" not in included_paths:
        return files_out, dirs_out

    # Stack items: (abs_dir_path, rel_prefix_without_trailing_slash, dir_key)
    stack: list[tuple[str, str, str]] = [(root_str, "", "./")]
    while stack:
        cur_path, rel_prefix, dir_key = stack.pop()
        try:
            with os.scandir(cur_path) as it:
                entries = list(it)
        except OSError:
            continue
        entries.sort(key=lambda e: e.name)
        dir_names: list[str] = []
        subdirs: list[tuple[str, str, str]] = []
        for entry in entries:
            name = entry.name
            rel = f"{rel_prefix}/{name}" if rel_prefix else name
            if included_paths is None or rel in included_paths or (rel + "/") in included_paths:
                dir_names.append(name)
            if entry.is_symlink():
                continue
            if entry.is_dir(follow_symlinks=False):
                if name in SKIPPED_DIRECTORIES:
                    continue
                sub_key = rel + "/"
                if included_paths is not None and sub_key not in included_paths:
                    continue
                subdirs.append((entry.path, rel, sub_key))
            elif entry.is_file(follow_symlinks=False):
                if included_paths is not None and rel not in included_paths:
                    continue
                mtime = entry.stat(follow_symlinks=False).st_mtime_ns if need_mtimes else 0
                files_out.append((rel, entry.path, mtime))
        dir_digest = hashlib.sha256("\n".join(dir_names).encode()).hexdigest()
        dir_mtime = os.stat(cur_path).st_mtime_ns if need_mtimes else 0
        dirs_out.append((dir_key, cur_path, dir_digest, dir_mtime))
        for item in reversed(subdirs):
            stack.append(item)
    return files_out, dirs_out


def inputs(workspace: Path, included_paths: set[str] | None = None):
    if included_paths is None:
        included_paths = tracked_paths(workspace)
    for root, directories, files in os.walk(workspace):
        # Never descend into a directory holding no tracked file: a restored
        # .build or cargo target holds hundreds of thousands of untracked files.
        directories[:] = sorted(
            d for d in directories
            if d not in SKIPPED_DIRECTORIES
            and (included_paths is None
                 or Path(root, d).relative_to(workspace).as_posix() + "/" in included_paths)
        )
        for name in sorted(files):
            path = Path(root, name)
            if path.is_symlink() or not path.is_file():
                continue
            relative = path.relative_to(workspace).as_posix()
            if included_paths is not None and relative not in included_paths:
                continue
            yield relative, path


def directories(workspace: Path, included_paths: set[str] | None = None):
    """Each directory `inputs` walks, keyed `<path>/` (the workspace is `./`)."""
    if included_paths is None:
        included_paths = tracked_paths(workspace)
    for root, children, _ in os.walk(workspace):
        children[:] = sorted(
            d for d in children
            if d not in SKIPPED_DIRECTORIES
            and not Path(root, d).is_symlink()
            and (included_paths is None
                 or Path(root, d).relative_to(workspace).as_posix() + "/" in included_paths)
        )
        path = Path(root)
        if path.is_symlink():
            continue
        relative = path.relative_to(workspace).as_posix() + "/"
        if included_paths is not None and relative not in included_paths:
            children[:] = []
            continue
        yield relative, path


def listing(path: Path, workspace: Path | None = None, included_paths: set[str] | None = None) -> str:
    """Digest of a directory's entry names, which is what moves its time."""
    names = os.listdir(path)
    if workspace is not None and included_paths is not None:
        names = [
            name for name in names
            if path.joinpath(name).relative_to(workspace).as_posix() in included_paths
            or path.joinpath(name).relative_to(workspace).as_posix() + "/" in included_paths
        ]
    return hashlib.sha256("\n".join(sorted(names)).encode()).hexdigest()


_PARALLEL_MIN_FILES = 64
_PARALLEL_CHUNK = 256


def record(workspace: Path, *, _included_paths: set[str] | None = None) -> dict[str, list]:
    included_paths = tracked_paths(workspace) if _included_paths is None else _included_paths
    files, dirs = _scan_tree(workspace, included_paths, need_mtimes=True)
    recorded: dict[str, list] = {}
    if len(files) >= _PARALLEL_MIN_FILES and not hasattr(_digest_path, "call_args_list"):
        chunks = [files[i:i + _PARALLEL_CHUNK] for i in range(0, len(files), _PARALLEL_CHUNK)]

        def hash_chunk(chunk: list[tuple[str, str, int]]) -> list[tuple[str, list]]:
            buf = None if _HAS_FILE_DIGEST else bytearray(256 * 1024)
            return [(rel, [_digest_path(full, buf), mtime]) for rel, full, mtime in chunk]

        workers = min(8, os.cpu_count() or 4, len(chunks))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for rows in pool.map(hash_chunk, chunks):
                for rel, val in rows:
                    recorded[rel] = val
    else:
        buf = None if _HAS_FILE_DIGEST else bytearray(256 * 1024)
        for rel, full, mtime in files:
            recorded[rel] = [_digest_path(full, buf), mtime]
    for key, _full, dir_digest, dir_mtime in dirs:
        recorded[key] = [dir_digest, dir_mtime]
    return recorded


def replay(workspace: Path, recorded: dict[str, list], *, _included_paths: set[str] | None = None) -> tuple[int, int]:
    """Replay recorded times; the counts are files only.

    A manifest recorded before directories were kept has no `<path>/` keys,
    and its directories keep the checkout time, as they always did.
    """
    restored = changed = 0
    included_paths = tracked_paths(workspace) if _included_paths is None else _included_paths
    files, dirs = _scan_tree(workspace, included_paths, need_mtimes=False)
    can_parallel = not hasattr(_digest_path, "call_args_list") and not hasattr(os.utime, "call_args_list")
    if len(files) >= _PARALLEL_MIN_FILES and can_parallel:
        chunks = [files[i:i + _PARALLEL_CHUNK] for i in range(0, len(files), _PARALLEL_CHUNK)]

        def replay_chunk(chunk: list[tuple[str, str, int]]) -> tuple[int, int]:
            buf = None if _HAS_FILE_DIGEST else bytearray(256 * 1024)
            c_restored = c_changed = 0
            for rel, full, _mtime in chunk:
                entry = recorded.get(rel)
                if entry is None or entry[0] != _digest_path(full, buf):
                    os.utime(full)
                    c_changed += 1
                    continue
                os.utime(full, ns=(entry[1], entry[1]))
                c_restored += 1
            return c_restored, c_changed

        workers = min(8, os.cpu_count() or 4, len(chunks))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for c_restored, c_changed in pool.map(replay_chunk, chunks):
                restored += c_restored
                changed += c_changed
    else:
        buf = None if _HAS_FILE_DIGEST else bytearray(256 * 1024)
        for rel, full, _mtime in files:
            entry = recorded.get(rel)
            if entry is None or entry[0] != _digest_path(full, buf):
                os.utime(full)
                changed += 1
                continue
            os.utime(full, ns=(entry[1], entry[1]))
            restored += 1
    # Setting a file's time never moves its directory's, so order is free.
    if len(dirs) >= _PARALLEL_MIN_FILES and can_parallel:
        dir_chunks = [dirs[i:i + _PARALLEL_CHUNK] for i in range(0, len(dirs), _PARALLEL_CHUNK)]

        def utime_dirs(chunk: list[tuple[str, str, str, int]]) -> None:
            for key, full, dir_digest, _dir_mtime in chunk:
                entry = recorded.get(key)
                if entry is not None and entry[0] == dir_digest:
                    os.utime(full, ns=(entry[1], entry[1]))

        workers = min(8, os.cpu_count() or 4, len(dir_chunks))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(utime_dirs, dir_chunks))
    else:
        for key, full, dir_digest, _dir_mtime in dirs:
            entry = recorded.get(key)
            if entry is not None and entry[0] == dir_digest:
                os.utime(full, ns=(entry[1], entry[1]))
    return restored, changed


def main(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] in {"record", "replay"}:
        workspace, manifest = Path(argv[2]).resolve(), Path(argv[3])
        included = tracked_paths(workspace)
        if included is None:
            # Without git's file list every file is an input, build products
            # included, and replay would give them recorded times.
            print(f"{workspace} is not the top of a git checkout; refusing to {argv[1]}", file=sys.stderr)
            return 1
        if argv[1] == "record":
            recorded = record(workspace, _included_paths=included)
            manifest.write_text(json.dumps(recorded, sort_keys=True))
            print(f"Recorded {len(recorded)} build inputs")
        else:
            restored, changed = replay(workspace, json.loads(manifest.read_text()), _included_paths=included)
            print(f"Replayed {restored} unchanged inputs; {changed} changed or new")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
