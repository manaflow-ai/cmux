"""Shared local checkout identity for dev-build generation and lookup.

The key version deliberately excludes manifests made with the older, incomplete
observation rules. A missing observation never produces a reuse key.
"""
from __future__ import annotations

import hashlib
import os
import stat
from pathlib import Path
from typing import Any, Dict, Optional

# Bound the cost of observing new files. A larger or special untracked input
# requires a normal build rather than a metadata-only approximation.
MAX_UNTRACKED_BYTES = 8 * 1024 * 1024
KEY_VERSION = "v2"


def _records(data: bytes) -> Optional[list[bytes]]:
    if not data:
        return []
    if not data.endswith(b"\0"):
        return None
    return data[:-1].split(b"\0")


def _file_observation(path: Path) -> Optional[bytes]:
    try:
        before = path.lstat()
        if stat.S_ISLNK(before.st_mode):
            contents = os.readlink(os.fsencode(path))
        elif stat.S_ISREG(before.st_mode) and before.st_size <= MAX_UNTRACKED_BYTES:
            with path.open("rb") as stream:
                contents = stream.read(MAX_UNTRACKED_BYTES + 1)
            if len(contents) != before.st_size:
                return None
        else:
            return None
        after = path.lstat()
        if (before.st_dev, before.st_ino, before.st_mode, before.st_size,
                before.st_mtime_ns, before.st_ctime_ns) != (
                after.st_dev, after.st_ino, after.st_mode, after.st_size,
                after.st_mtime_ns, after.st_ctime_ns):
            return None
        return str(stat.S_IMODE(before.st_mode)).encode() + b"\0" + contents
    except OSError:
        return None


def compute_checkout_identity(repo: Path, configuration: str, *, git, git_bytes) -> Dict[str, Any]:
    """Observe a checkout without modifying it or contacting a remote."""
    repo = repo.resolve()
    head = (git(repo, "rev-parse", "--verify", "-q", "HEAD") or "").strip()
    tree = (git(repo, "rev-parse", "--verify", "-q", "HEAD^{tree}") or "").strip()
    status = git_bytes(repo, "status", "--porcelain=v1", "-z", "-uall",
                       "--no-renames", "--ignore-submodules=none")
    cfg = (configuration or "Debug").strip()
    result = {"head_sha": head, "tree_sha": tree, "dirty": status != b"",
              "dirty_fingerprint": "", "configuration": cfg, "dedup_key": ""}
    if not head or not tree or status is None:
        return result
    records = _records(status)
    if records is None:
        return result
    if records:
        if any(len(record) < 4 or record[2:3] != b" " or
               b"U" in record[:2] or record[:2] in (b"AA", b"DD")
               for record in records):
            return result

        # A gitlink can point at a dirty nested checkout whose file bytes
        # aren't represented by the parent repository's diff.
        raw = git_bytes(repo, "diff", "--raw", "-z", "--no-renames",
                        "--ignore-submodules=none", "HEAD", "--")
        raw_records = _records(raw) if raw is not None else None
        if raw_records is None or len(raw_records) % 2:
            return result
        for record in raw_records[::2]:
            fields = record.split()
            if len(fields) != 5 or not fields[0].startswith(b":"):
                return result
            if fields[0] == b":160000" or fields[1] == b"160000":
                return result

        diff = git_bytes(repo, "diff", "--binary", "--full-index", "--no-ext-diff",
                         "--no-textconv", "--no-renames", "--ignore-submodules=none",
                         "HEAD", "--")
        if diff is None:
            return result
        h = hashlib.sha256()

        def add(value: bytes) -> None:
            h.update(len(value).to_bytes(8, "big"))
            h.update(value)

        add(status)
        add(diff)
        for rel in sorted(record[3:] for record in records if record.startswith(b"?? ")):
            observation = _file_observation(repo / os.fsdecode(rel))
            if observation is None:
                return result
            add(rel)
            add(observation)
        result["dirty_fingerprint"] = h.hexdigest()[:16]

    result["dedup_key"] = f"{KEY_VERSION}:{tree}:{result['dirty_fingerprint'] or 'clean'}:{cfg.lower()}"
    return result
