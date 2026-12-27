#!/usr/bin/env python3
"""Verify the Neko gallery's pinned asset bytes and report licensed candidate coverage.

Use --ref SHA for the same measurement on a committed tree (including the base).
This measures reproducible review coverage, not runtime performance or visual quality.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess

ROOT = Path(__file__).resolve().parents[2]
DIRECTORY = "design/icons/neko-candidates/"


def _read_bytes_local(path: Path) -> bytes | None:
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None
        sz = st.st_size
        if sz == 0:
            return b""
        chunk = os.read(fd, sz)
        if len(chunk) < sz:
            parts = [chunk]
            rem = sz - len(chunk)
            while rem > 0:
                more = os.read(fd, rem)
                if not more:
                    break
                parts.append(more)
                rem -= len(more)
            return b"".join(parts)
        return chunk
    except OSError:
        return None
    finally:
        os.close(fd)


class _GitCatFileBatch:
    """Persistent single `git cat-file --batch` reader (1 subprocess instead of N `git show` forks)."""

    def __init__(self, root: Path):
        self._proc = subprocess.Popen(
            ["git", "cat-file", "--batch"],
            cwd=root,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )

    def read(self, spec: str) -> bytes | None:
        assert self._proc.stdin is not None and self._proc.stdout is not None
        self._proc.stdin.write((spec + "\n").encode("utf-8"))
        self._proc.stdin.flush()
        header = self._proc.stdout.readline()
        if not header:
            return None
        parts = header.split()
        if len(parts) >= 2 and parts[-1] == b"missing":
            return None
        if len(parts) < 3 or parts[1] != b"blob":
            if len(parts) >= 3 and parts[2].isdigit():
                self._proc.stdout.read(int(parts[2]) + 1)
            return None
        size = int(parts[2])
        data = self._proc.stdout.read(size)
        self._proc.stdout.read(1)  # trailing newline
        return data

    def close(self) -> None:
        if self._proc.stdin is not None:
            self._proc.stdin.close()
        if self._proc.stdout is not None:
            self._proc.stdout.close()
        self._proc.wait()

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()


def inventory(ref=None):
    if ref:
        with _GitCatFileBatch(ROOT) as batch:
            raw = batch.read(f"{ref}:{DIRECTORY}manifest.json")
            if raw is None:
                return {"licensed_gallery_candidates": 0}
            candidates = json.loads(raw)["candidates"]
            for candidate in candidates:
                for name, source in candidate["files"].items():
                    data = batch.read(f"{ref}:{DIRECTORY}{source['path']}")
                    if data is None or hashlib.sha256(data).hexdigest() != source["sha256"]:
                        raise ValueError(f"{candidate['id']} {name}: missing or changed bytes")
            return {"licensed_gallery_candidates": len(candidates)}

    raw = _read_bytes_local(ROOT / (DIRECTORY + "manifest.json"))
    if raw is None:
        return {"licensed_gallery_candidates": 0}
    candidates = json.loads(raw)["candidates"]
    for candidate in candidates:
        for name, source in candidate["files"].items():
            data = _read_bytes_local(ROOT / (DIRECTORY + source["path"]))
            if data is None or hashlib.sha256(data).hexdigest() != source["sha256"]:
                raise ValueError(f"{candidate['id']} {name}: missing or changed bytes")
    return {"licensed_gallery_candidates": len(candidates)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref")
    args = parser.parse_args()
    print(json.dumps(inventory(args.ref), sort_keys=True))
