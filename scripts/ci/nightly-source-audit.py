#!/usr/bin/env python3
"""Offline audit of a prepared nightly-source.sh v1 pack, without a checkout.

Explicit maintenance operation only. Index into private scratch storage, verify
that the pack contains the exact commit, sparse policy and required objects.
The published generation is read-only. A failure is never a deletion receipt.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402


class Unproven(Exception):
    pass


def git(repo: Path, *args: str, input_bytes: bytes | None = None) -> bytes:
    # A fresh bare repository, no inherited alternates, credential config or
    # promisor remote: missing objects must fail locally.
    env = {"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C",
           "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"}
    return run_bounded(["git", "--no-replace-objects", "-C", str(repo), *args],
                          input=input_bytes, capture_output=True, check=True,
                          timeout=120, env=env).stdout


def fingerprint(path: Path) -> tuple:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise Unproven("generation member is not a regular file")
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def audit(store: Path, sha: str) -> dict:
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise Unproven("expected exact SHA-1 commit")
    source = store.resolve() / "v1" / sha
    members = [source / name for name in ("source.pack", "sha", "sparse-checkout")]
    pack, marker, sparse = members
    before = [fingerprint(path) for path in members]
    if marker.read_text(encoding="ascii").strip() != sha:
        raise Unproven("commit marker mismatch")
    policy = sparse.read_bytes()
    with tempfile.TemporaryDirectory(prefix="nightly-source-audit-") as scratch:
        repo = Path(scratch)
        git(repo, "init", "--bare", "--object-format=sha1", "-q")
        packdir = repo / "objects" / "pack"
        idx = packdir / "audit.idx"
        digest = git(repo, "index-pack", "--no-rev-index", "-o", str(idx), str(pack)).decode("ascii").strip()
        if not re.fullmatch(r"[0-9a-f]{40}", digest):
            raise Unproven("unexpected pack checksum")
        target = packdir / ("pack-" + digest)
        idx.rename(target.with_suffix(".idx"))
        # Symlink only in disposable scratch; Git reads the original pack in
        # place. No second full pack copy or worktree expansion is needed.
        target.with_suffix(".pack").symlink_to(pack)
        idx_bytes = target.with_suffix(".idx").read_bytes()
        with ThreadPoolExecutor(max_workers=4) as pool:
            type_fut = pool.submit(git, repo, "cat-file", "-t", sha)
            root_fut = pool.submit(git, repo, "rev-parse", sha + "^{tree}")
            tree_fut = pool.submit(git, repo, "ls-tree", "-r", "-t", "-z", "--full-tree", sha)
            index_fut = pool.submit(git, repo, "show-index", input_bytes=idx_bytes)
            if type_fut.result().strip() != b"commit":
                raise Unproven("selected object is not a commit")
            root = root_fut.result().strip()
            tree_raw = tree_fut.result()
            index = index_fut.result()
        entries = []
        for entry in tree_raw.split(b"\0"):
            if entry:
                meta, name = entry.split(b"\t", 1)
                _, kind, oid = meta.split()
                entries.append((kind, oid, name))
        policy_blob = next((oid for kind, oid, name in entries
                            if name == b".github/checkout-lean.json" and kind == b"blob"), None)
        expected = b"/*\n!/cmux-next-ios/verify/\n"
        if policy_blob is not None:
            values = json.loads(git(repo, "cat-file", "blob", policy_blob.decode("ascii")))["sparse_checkout"]
            if not isinstance(values, list) or any(not isinstance(v, str) for v in values):
                raise Unproven("invalid sparse policy")
            expected = ("\n".join(values) + "\n").encode("utf-8")
        if policy != expected:
            raise Unproven("sparse policy mismatch")
        # Match v1's producer: trees are always included; only blobs under
        # literal !/ prefixes are omitted, and submodule gitlinks are external.
        drops = tuple(p[2:] for p in policy.split() if p.startswith(b"!/"))
        required = {sha.encode("ascii"), root}
        required.update(oid for kind, oid, name in entries
                        if kind != b"commit" and not (kind == b"blob" and name.startswith(drops)))
        present = {line.split()[1] for line in index.splitlines() if line}
        missing = required - present
        if missing:
            raise Unproven(f"{len(missing)} required object(s) absent from pack")
    if [fingerprint(path) for path in members] != before:
        raise Unproven("generation changed during audit")
    return {"status": "verified", "commit": sha, "pack_checksum": digest,
            "pack_bytes": before[0][2], "required_objects": len(required),
            "scope": "v1-pack-and-sparse-object-coverage"}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sha")
    parser.add_argument("store", type=Path)
    args = parser.parse_args()
    try:
        result = audit(args.store, args.sha)
    except Unproven as exc:
        result = {"status": "unproven", "reason": str(exc)}
    except (OSError, ValueError, KeyError, TypeError, IndexError, subprocess.SubprocessError):
        result = {"status": "unproven", "reason": "local read or Git verification failed"}
    print(json.dumps(result, sort_keys=True))
    return 0 if result["status"] == "verified" else 2


if __name__ == "__main__":
    raise SystemExit(main())
