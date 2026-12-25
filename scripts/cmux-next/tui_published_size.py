#!/usr/bin/env python3
"""Compare a built cmux-tui with the last published one of the same target; fail when it grew by more than 5 %.

    tui_published_size.py TARGET BINARY

On 2026-12-25 a newer build script would have put the embedded Tailscale and its Go runtime into the macOS cmux-tui
(+24.8 MB, +8.9 %, same Rust sources), and nothing but a comparison by hand showed it. The last published one is the
tree that channels/feat-cmux-next.json names. A target that tree does not hold, or a size that cannot be read, is a
warning, never a failure. CMUX_TUI_SIZE_GROWTH_PCT (a repository variable) raises the limit for growth that is wanted;
once that build is published it is the new measure. Detector: tests/test_cmux_tui_published_size.py.
"""
from __future__ import annotations

import json
import os
import re
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("CMUX_TUI_FILES_BASE", "https://files.cmux.com/cmux-tui")
LIMIT_PCT = 5.0


def ask(url: str, method: str = "GET"):
    return urllib.request.urlopen(urllib.request.Request(url, method=method, headers={"User-Agent": "cmux-ci"}), timeout=20)


def published_size(target: str) -> tuple[int, str]:
    """(bytes, tree key) of TARGET's last published cmux-tui; OSError or ValueError when it cannot be told."""
    with ask(f"{BASE}/channels/feat-cmux-next.json") as r:
        key = str(json.load(r).get("key", ""))
    if not re.fullmatch(r"[0-9a-f]{40}", key):
        raise ValueError("the channel names no tree")
    with ask(f"{BASE}/tree/{key}/cmux-tui-{target}", "HEAD") as r:
        size = int(r.headers.get("Content-Length") or 0)
    if size <= 0:
        raise ValueError(f"tree {key[:12]} gives no size")
    return size, key


def limit_pct() -> float:
    try:
        return max(LIMIT_PCT, float(os.environ.get("CMUX_TUI_SIZE_GROWTH_PCT") or LIMIT_PCT))
    except ValueError:
        return LIMIT_PCT


def main(argv: list[str]) -> int:
    target, path = argv
    size = os.path.getsize(path)
    try:
        was, key = published_size(target)
    except (OSError, ValueError) as e:
        print(f"::warning title=cmux-tui size not compared::{target}: {size} bytes; no published size to compare with ({e})")
        return 0
    pct, limit = 100 * (size / was - 1), limit_pct()
    line = f"{target}: {size} bytes, published {was} (tree {key[:12]}), {pct:+.2f} %"
    if size * 100 > was * (100 + limit):
        print(f"::error title=cmux-tui grew by more than {limit:g} %::{line}. Look for a dependency or cargo feature that "
              "came in with the build, not the source. If the growth is wanted, set the repository variable "
              "CMUX_TUI_SIZE_GROWTH_PCT above it until this build is published.")
        return 1
    print(f"cmux-tui size: {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
