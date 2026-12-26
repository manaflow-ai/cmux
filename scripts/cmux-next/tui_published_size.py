#!/usr/bin/env python3
"""Compare a built cmux-tui with the last published one of the same target; fail when it grew by more than 5 %.

    tui_published_size.py TARGET BINARY

On 2026-12-25 a newer build script would have put the embedded Tailscale and its Go runtime into the macOS cmux-tui
(+24.8 MB, +8.9 %, same Rust sources), and nothing but a comparison by hand showed it. The last published one is the
tree that channels/feat-cmux-next.json names. A target that tree does not hold, or a size that cannot be read, is a
warning, never a failure. CMUX_TUI_SIZE_GROWTH_PCT (a repository variable) raises the limit for growth that is wanted;
once that build is published it is the new measure. Detector: tests/test_cmux_tui_published_size.py.

A macOS binary is compared by the part that is loaded and run, without __LINKEDIT (symbol names, debug entries, the
signature): Apple's linker keeps 3.8 million debug entries that the linker of the Linux cross build drops, so the same
program from a Mac was +28 % as a file and +0.13 % loaded (2026-12-25). A file that grew that way alone is a warning.
"""
from __future__ import annotations

import json
import os
import re
import struct
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("CMUX_TUI_FILES_BASE", "https://files.cmux.com/cmux-tui")
LIMIT_PCT = 5.0
HEAD_BYTES = 65536  # a Mach-O names its segments in its first few KB


def ask(url: str, method: str = "GET", **headers: str):
    return urllib.request.urlopen(
        urllib.request.Request(url, method=method, headers={"User-Agent": "cmux-ci", **headers}), timeout=20)


def loaded_size(head: bytes) -> int:
    """The bytes a 64-bit Mach-O loads, all segments but __LINKEDIT, from its first bytes; 0 when HEAD is no such file."""
    if len(head) < 32 or struct.unpack_from("<I", head)[0] != 0xFEEDFACF:
        return 0
    count, length = struct.unpack_from("<II", head, 16)
    if 32 + length > len(head):
        return 0
    total, at = 0, 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", head, at)
        if command == 0x19 and head[at + 8:at + 24].rstrip(b"\0") != b"__LINKEDIT":  # LC_SEGMENT_64
            total += struct.unpack_from("<Q", head, at + 48)[0]  # filesize
        at += size
    return total


def published_size(target: str) -> tuple[int, str, int]:
    """(bytes, tree key, loaded bytes or 0) of TARGET's last published cmux-tui; OSError or ValueError when unknown."""
    with ask(f"{BASE}/channels/feat-cmux-next.json") as r:
        key = str(json.load(r).get("key", ""))
    if not re.fullmatch(r"[0-9a-f]{40}", key):
        raise ValueError("the channel names no tree")
    with ask(f"{BASE}/tree/{key}/cmux-tui-{target}", "HEAD") as r:
        size = int(r.headers.get("Content-Length") or 0)
    if size <= 0:
        raise ValueError(f"tree {key[:12]} gives no size")
    loaded = 0
    if target.endswith("-apple-darwin"):
        with ask(f"{BASE}/tree/{key}/cmux-tui-{target}", Range=f"bytes=0-{HEAD_BYTES - 1}") as r:
            loaded = loaded_size(r.read(HEAD_BYTES))
    return size, key, loaded


def limit_pct() -> float:
    try:
        return max(LIMIT_PCT, float(os.environ.get("CMUX_TUI_SIZE_GROWTH_PCT") or LIMIT_PCT))
    except ValueError:
        return LIMIT_PCT


def main(argv: list[str]) -> int:
    target, path = argv
    size = os.path.getsize(path)
    try:
        was, key, was_loaded = published_size(target)
    except (OSError, ValueError) as e:
        print(f"::warning title=cmux-tui size not compared::{target}: {size} bytes; no published size to compare with ({e})")
        return 0
    limit = limit_pct()
    line = f"{target}: {size} bytes, published {was} (tree {key[:12]}), {100 * (size / was - 1):+.2f} %"
    with open(path, "rb") as f:
        loaded = loaded_size(f.read(HEAD_BYTES))
    if loaded and was_loaded:
        line += f"; loaded {loaded}, published {was_loaded}, {100 * (loaded / was_loaded - 1):+.2f} %"
        if size * 100 > was * (100 + limit) and loaded * 100 <= was_loaded * (100 + limit):
            print(f"::warning title=cmux-tui file grew, not its code::{line}. Symbol names or debug entries only.")
            return 0
        size, was = loaded, was_loaded
    if size * 100 > was * (100 + limit):
        print(f"::error title=cmux-tui grew by more than {limit:g} %::{line}. Look for a dependency or cargo feature that "
              "came in with the build, not the source. If the growth is wanted, set the repository variable "
              "CMUX_TUI_SIZE_GROWTH_PCT above it until this build is published.")
        return 1
    print(f"cmux-tui size: {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
