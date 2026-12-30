#!/usr/bin/env python3
"""The input-tree key of a job whose inputs are its workflow's `on.pull_request.paths`, for .github/actions/tree-result.

    paths_tree_key.py --workflow .github/workflows/backend.yml --job api-workerd-3 [--commit HEAD] [--also-file F]

A workflow whose `pull_request.paths` already decides whether it runs at all says, by that list, which files its
jobs read. This prints one hash of the git object id of each of those paths at COMMIT (a directory's tree id covers
every file under it; an absent path hashes as absent), the workflow file's own blob and the job id. Two commits with
the same key give the job the same files, so a green result of the job for one is its result for the other
(scripts/ci/tree_result.py), on the same terms the `paths` filter already trusts when it skips the workflow.

The workflow file is always one of the hashed paths: a change to the job's own steps, its matrix or a tool version
pinned there is a new key.

--vitest-root R --vitest-shard I/N keys one shard of a Vitest suite under R (include `test/**/*.test.ts`) by its own
test files only: every keyed file except the suite's other `*.test.ts` files, plus the names and blobs of the files
Vitest 4's BaseSequencer.shard puts in shard I of N (sorted by sha1 of `/test/...`, split by calculateShardRange).
A change to one test file then reruns the one shard that runs it. --list-shard prints that file list instead of a
key; backend.yml saves a shard's record only when the files the shard ran equal it, so a Vitest that splits another
way records nothing (no reuse), never a wrong pass.

--also-file names a small list (one path per line, `#` comments) of what the job reads beyond `pull_request.paths`:
a toolchain pin (.node-version), a fixture another tree owns. The list file and every path in it, read at COMMIT,
are hashed too. scripts/ci/reuse_inputs_closed.py checks that the keyed paths read nothing outside them.

Prints nothing (no key: the job runs, nothing is reused) when the list cannot be read whole: no `pull_request.paths`,
a pattern this reader does not map to a path (a `*` anywhere but a trailing `/**`, a `!` exclusion), or git failing.

Test: tests/test_ci_paths_tree_key.py.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import subprocess
import sys

KEY_VERSION = "paths-tree-key/1"


def pull_request_paths(text: str) -> list[str] | None:
    """The entries of `on: pull_request: paths:` in a workflow's text, or None when there is no such list.
    A line reader, not YAML: it takes the block under `pull_request:` (two-space indent) and its `paths:` list."""
    lines = text.splitlines()
    in_on = in_pr = in_paths = False
    paths: list[str] = []
    found = False
    for line in lines:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            if in_paths:
                break
            in_on = line.rstrip() in ("on:", '"on":', "'on':")
            in_pr = in_paths = False
            continue
        if not in_on:
            continue
        if indent == 2:
            if in_paths:
                break
            in_pr = line.strip() == "pull_request:"
            continue
        if not in_pr:
            continue
        if indent == 4:
            if in_paths:
                break
            in_paths = line.strip() == "paths:"
            found = found or in_paths
            continue
        if in_paths:
            m = re.fullmatch(r"\s*-\s*(['\"]?)(.*?)\1\s*(#.*)?", line)
            if not m:
                return None
            paths.append(m.group(2))
    return paths if found and paths else None


def pathspec(pattern: str) -> str | None:
    """A `paths` pattern as the path whose object id covers it: `dir/**` is `dir`, a plain file is itself; anything
    else (another glob, an exclusion) is None, so the caller gives no key."""
    if pattern.startswith("!"):
        return None
    if pattern.endswith("/**"):
        pattern = pattern[:-3]
    if not pattern or any(c in pattern for c in "*?[]"):
        return None
    return pattern.rstrip("/")


def object_id(commit: str, path: str, cwd: str | None = None) -> str:
    """`mode type oid` of PATH at COMMIT (`git ls-tree`), or `absent`."""
    done = subprocess.run(["git", "ls-tree", "--full-tree", commit, "--", path], capture_output=True, text=True,
                          check=True, cwd=cwd, timeout=60)
    for row in done.stdout.splitlines():
        meta, _, name = row.partition("\t")
        if name == path:
            return meta
    return "absent"


_ORIG_OBJECT_ID = object_id


def object_ids(commit: str, paths: list[str], cwd: str | None = None) -> dict[str, str]:
    """Resolve `mode type oid` for many PATHS at COMMIT in one `git ls-tree` call."""
    unique = list(dict.fromkeys(paths))
    if not unique:
        return {}
    if object_id is not _ORIG_OBJECT_ID or len(unique) == 1:
        return {p: object_id(commit, p, cwd) for p in unique}
    done = subprocess.run(
        ["git", "-c", "core.quotePath=false", "ls-tree", "--full-tree", "-z", commit, "--", *unique],
        capture_output=True, text=True, check=True, cwd=cwd, timeout=60,
    )
    found: dict[str, str] = {}
    for row in done.stdout.split("\0"):
        if not row:
            continue
        meta, sep, name = row.partition("\t")
        if sep:
            found[name] = meta
    return {p: found.get(p, "absent") for p in unique}


def _show_blobs(commit: str, paths: list[str], cwd: str | None = None) -> dict[str, str]:
    """Read required blobs at COMMIT in one `git cat-file --batch` fork."""
    if len(paths) == 1:
        out = subprocess.run(["git", "show", f"{commit}:{paths[0]}"], capture_output=True, text=True,
                             check=True, cwd=cwd, timeout=60).stdout
        return {paths[0]: out}
    payload = "".join(f"{commit}:{p}\n" for p in paths).encode("utf-8")
    proc = subprocess.run(["git", "cat-file", "--batch"], input=payload, capture_output=True,
                          check=True, cwd=cwd, timeout=60)
    data = proc.stdout
    out: dict[str, str] = {}
    pos = 0
    for p in paths:
        nl = data.find(b"\n", pos)
        if nl < 0:
            raise subprocess.CalledProcessError(1, ["git", "cat-file", "--batch"])
        header = data[pos:nl].decode("utf-8", errors="replace")
        pos = nl + 1
        parts = header.rsplit(" ", 2)
        if len(parts) != 3 or parts[1] != "blob" or not parts[2].isdigit():
            raise subprocess.CalledProcessError(1, ["git", "cat-file", "--batch"])
        size = int(parts[2])
        out[p] = data[pos : pos + size].decode("utf-8", errors="replace")
        pos += size + 1
    return out


def also_paths(text: str) -> list[str] | None:
    """The paths of an --also-file (one per line, `#` comments); None when a line is not a plain path. `skip:` and
    `not-read:` lines are scripts/ci/reuse_inputs_closed.py's (what no reused job runs or reads); they add no path."""
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line or line.startswith(("skip:", "not-read:")):
            continue
        if line.startswith(("/", "!")) or ".." in line.split("/") or any(c in line for c in "*?[]"):
            return None
        out.append(line.rstrip("/"))
    return out


TEST_SUFFIX = ".test.ts"


def vitest_shard_files(tests: list[str], root: str, index: int, count: int) -> list[str]:
    """The files of TESTS (repo paths under ROOT) that Vitest 4 runs in shard INDEX of COUNT: BaseSequencer.shard sorts
    by sha1 of the path from the project root (`/test/a.test.ts`) and slices by calculateShardRange."""
    specs = sorted(tests, key=lambda p: hashlib.sha1(("/" + os.path.relpath(p, root)).encode()).hexdigest())
    base, rem = divmod(len(specs), count)
    if rem >= index:
        start, end = (base + 1) * (index - 1), (base + 1) * index
    else:
        start = rem * (base + 1) + (index - rem - 1) * base
        end = start + base
    return specs[start:end]


def suite_tests(listing: list[tuple[str, str]], root: str) -> list[str]:
    prefix = root.rstrip("/") + "/test/"
    return sorted(path for _, path in listing if path.startswith(prefix) and path.endswith(TEST_SUFFIX))


def recursive_listing(commit: str, paths: list[str], cwd: str | None = None) -> list[tuple[str, str]]:
    """(`mode type oid`, path) of every file under PATHS at COMMIT."""
    done = subprocess.run(["git", "ls-tree", "-r", "--full-tree", commit, "--", *paths], capture_output=True,
                          text=True, check=True, cwd=cwd)
    return [tuple(row.split("\t", 1)) for row in done.stdout.splitlines() if "\t" in row]  # type: ignore[misc]


def parse_shard(text: str) -> tuple[int, int]:
    index, count = (int(x) for x in text.split("/", 1))
    if not 1 <= index <= count:
        raise ValueError(text)
    return index, count


def key(workflow: str, job: str, commit: str = "HEAD", cwd: str | None = None,
        also_file: str | None = None, vitest_root: str | None = None, vitest_shard: str | None = None) -> str | None:
    try:
        want = [workflow, also_file] if also_file else [workflow]
        blobs = _show_blobs(commit, want, cwd)
        text = blobs[workflow]
        also_text = blobs[also_file] if also_file else ""
    except (subprocess.CalledProcessError, OSError):
        return None
    patterns = pull_request_paths(text)
    if patterns is None:
        return None
    specs = [pathspec(p) for p in patterns]
    if any(s is None for s in specs):
        return None
    also = also_paths(also_text)
    if also is None:
        return None
    if also_file:
        also.append(also_file)
    digest = hashlib.sha256(f"{KEY_VERSION}\0{workflow}\0{job}\0".encode())
    keyed = sorted(set(specs) | set(also) | {workflow})
    if vitest_root or vitest_shard:
        if not (vitest_root and vitest_shard):
            return None
        try:
            index, count = parse_shard(vitest_shard)
            listing = recursive_listing(commit, keyed, cwd)
        except (ValueError, subprocess.CalledProcessError, OSError):
            return None
        tests = suite_tests(listing, vitest_root)
        if not tests:
            return None
        mine = set(vitest_shard_files(tests, vitest_root, index, count))
        others = set(tests) - mine
        digest.update(f"vitest-shard\0{vitest_root}\0{index}/{count}\0{len(tests)}\n".encode())
        for meta, path in sorted(listing, key=lambda row: row[1]):
            if path not in others:
                digest.update(f"{path}\0{meta}\n".encode())
        return digest.hexdigest()
    try:
        oids = object_ids(commit, keyed, cwd)
        for path in keyed:
            digest.update(f"{path}\0{oids[path]}\n".encode())
    except (subprocess.CalledProcessError, OSError):
        return None
    return digest.hexdigest()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--workflow", required=True)
    parser.add_argument("--job", required=True)
    parser.add_argument("--commit", default="HEAD")
    parser.add_argument("--also-file")
    parser.add_argument("--vitest-root")
    parser.add_argument("--vitest-shard", help="I/N")
    parser.add_argument("--list-shard", action="store_true", help="print the shard's test files, not a key")
    args = parser.parse_args(argv)
    if args.list_shard:
        index, count = parse_shard(args.vitest_shard)
        tests = suite_tests(recursive_listing(args.commit, [args.vitest_root]), args.vitest_root)
        print("\n".join(vitest_shard_files(tests, args.vitest_root, index, count)))
        return 0
    found = key(args.workflow, args.job, args.commit, also_file=args.also_file, vitest_root=args.vitest_root,
                vitest_shard=args.vitest_shard)
    if found is None:
        print(f"paths_tree_key: no key for {args.workflow} {args.job}: the job runs", file=sys.stderr)
        return 0
    print(found)
    return 0


if __name__ == "__main__":
    sys.exit(main())
