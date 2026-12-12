"""Verified reader for an explicitly provisioned repository-scoped artifact store.

Extracted from the prepared-artifact pilot (#5369) so the runtime-token
consumer can use the same manifest and chunk format.
"""
from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Callable


def prepared_archive(root: Path, repo: str, artifact: dict, dest: Path, *,
                     cancelled: Callable[[], bool] = lambda: False) -> bool:
    """Read a repo-scoped prepared archive. Never use its manifest as authorization."""
    repo_parts = repo.split("/")
    digest = artifact.get("digest") or ""
    size = artifact.get("size_in_bytes")
    if (type(size) not in (int, str) or not str(size).isascii() or not str(size).isdecimal() or len(str(size)) > 12
            or not 0 < int(size) <= 16384 * (8 << 20) or cancelled()):
        return False
    if (len(repo_parts) != 2 or any(not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", p) for p in repo_parts)
            or not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest)):
        return False
    expected = digest.removeprefix("sha256:")
    scoped = root.joinpath(*repo_parts)
    manifest = scoped / "archives" / f"{expected}.json"
    partial = dest.with_suffix(".prepared")
    try:
        if scoped.resolve() != root.resolve().joinpath(*repo_parts):
            return False
        if (manifest.parent.is_symlink() or (scoped / "chunks").is_symlink()
                or manifest.is_symlink() or not manifest.is_file()):
            return False
        with manifest.open("rb") as handle:
            encoded = handle.read((2 << 20) + 1)
        if len(encoded) > 2 << 20:
            return False
        data = json.loads(encoded)
        if not isinstance(data, dict) or data.get("schema") != 1 or type(data.get("schema")) is not int:
            return False
        entries = data.get("chunks")
        if not isinstance(entries, list) or not 1 <= len(entries) <= 16384:
            return False
        remaining = int(size)
        sha = hashlib.sha256()
        with partial.open("xb") as out:
            for entry in entries:
                if cancelled() or not isinstance(entry, dict):
                    return False
                key, size = entry.get("sha256"), entry.get("size")
                if not isinstance(key, str) or not re.fullmatch(r"[0-9a-f]{64}", key):
                    return False
                if type(size) is not int or not 0 < size <= min(8 << 20, remaining):
                    return False
                chunk = scoped / "chunks" / key
                if chunk.is_symlink() or not chunk.is_file():
                    return False
                with chunk.open("rb") as handle:
                    payload = handle.read(size + 1)
                if len(payload) != size or hashlib.sha256(payload).hexdigest() != key:
                    return False
                out.write(payload)
                sha.update(payload)
                remaining -= size
        if cancelled() or remaining != 0 or sha.hexdigest() != expected:
            return False
        partial.replace(dest)
        print(f"verified {digest} from repository-scoped prepared chunks")
        return True
    except (OSError, ValueError, TypeError, RecursionError):
        return False
    finally:
        partial.unlink(missing_ok=True)
