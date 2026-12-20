#!/usr/bin/env python3
"""Perf source guard (invariant I5): no CATransaction.flush
and no window capture in Packages/macOS/CmuxNext/Sources outside the capture helpers, the
screenshot actions and the debug tools. A theme change captures no window and forces no commit.

A reviewed exception carries `// perf-gate-ok: <reason>` on the line or the line above it.

This is the perf gate's source guard (scripts/cmux-next/perf-gate.py), here on its own so it runs
without an app: in the `cmux-next checks` job (on pushes and pull requests) and in the pre-push gate
(scripts/cmux-next/prepush-gate.py). The perf gate itself runs only where the scheme compiles, which
a direct push to feat-cmux-next skips; two hits landed that way (36c5b4217488, 715f623c97e1).

Usage: scripts/cmux-next/check-perf-source-guard.py [repo-root]
Prints `path:line: rule: source` for each hit and exits 1 when there is one.
"""

from __future__ import annotations

import multiprocessing
import os
import re
import sys
import threading

SOURCES = "Packages/macOS/CmuxNext/Sources"
ALLOW = re.compile(r"//\s*perf-gate-ok:\s*\S")
# Window capture APIs and the files that may use them.
CAPTURE = re.compile(r"CGWindowListCreateImage|CGDisplayCreateImage|SCScreenshotManager|\.renderSnapshot\(\)"
                     r"|\.compositedSnapshot\(|\.childWindowsSnapshot\(|\.floatingWindowsSnapshot\(\)|\.writeSnapshot\(to"
                     # The screenshot helpers' own entry points (NSWindow+Screenshot.swift).
                     r"|\.screenshotImage\(|\.screenCaptureKitSnapshot\(")
CAPTURE_FILES = re.compile(
    # The capture helpers.
    r"/CmuxNextDesign/Windows/(NSWindow\+Snapshot|NSWindow\+Screenshot|WindowFrame)\.swift$"
    # The window, pane and tab screenshot actions' image: a capture is what the person asked for.
    r"|/CmuxNextApp/Screenshots/AppWindowImage\.swift$"
    # The debug tools.
    r"|/CmuxNextApp/Control/Debug[^/]*\.swift$|/CmuxNextApp/Focus/DebugPaletteCapture\.swift$"
    r"|/CmuxNextApp/Popups/DebugPopups\.swift$")
FLUSH = re.compile(r"\bCATransaction\.flush\(")


def scan_file(rel: str, text: str) -> list[str]:
    """The hits in one file; `rel` is its path from the repository root."""
    hits = []
    lines = text.splitlines()
    for i, line in enumerate(lines):
        code = line.split("//", 1)[0]
        rule = None
        if FLUSH.search(code):
            rule = "CATransaction.flush forces a commit"
        elif CAPTURE.search(code) and not CAPTURE_FILES.search("/" + rel):
            rule = "window capture outside the capture helpers, screenshot actions and debug tools"
        if rule and not (ALLOW.search(line) or (i and ALLOW.search(lines[i - 1]))):
            hits.append(f"{rel}:{i + 1}: {rule}: {line.strip()[:120]}")
    return hits


def swift_files(root: str) -> list[str]:
    """Every Swift file under SOURCES, as paths from `root`, sorted."""
    found = []
    for directory, _, names in os.walk(os.path.join(root, SOURCES)):
        found += [os.path.relpath(os.path.join(directory, name), root).replace(os.sep, "/")
                  for name in names if name.endswith(".swift")]
    return sorted(found)


_PREFILTER_B = re.compile(
    rb"CATransaction\.flush\(|CGWindowListCreateImage|CGDisplayCreateImage|SCScreenshotManager"
    rb"|\.(?:renderSnapshot\(\)|compositedSnapshot\(|childWindowsSnapshot\(|floatingWindowsSnapshot\(\)"
    rb"|writeSnapshot\(to|screenshotImage\(|screenCaptureKitSnapshot\()"
)
_PERF_SCAN_ROOT: str | None = None


def _scan_perf_chunk(rels: list[str]) -> list[str]:
    assert _PERF_SCAN_ROOT is not None
    root = _PERF_SCAN_ROOT
    hits: list[str] = []
    for rel in rels:
        try:
            with open(os.path.join(root, rel), "rb") as stream:
                raw = stream.read()
        except OSError:
            continue
        if _PREFILTER_B.search(raw) is None:
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        hits.extend(scan_file(rel, text))
    return hits


def scan(root: str) -> tuple[list[str], int]:
    """(hits, files scanned) for the tree at `root`."""
    global _PERF_SCAN_ROOT
    files = swift_files(root)
    prev_root = _PERF_SCAN_ROOT
    _PERF_SCAN_ROOT = root
    try:
        workers = min(os.cpu_count() or 1, 8)
        if (
            len(files) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_perf_chunk", None) is _scan_perf_chunk
        ):
            step = (len(files) + workers - 1) // workers
            chunks = [files[i:i + step] for i in range(0, len(files), step)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_perf_chunk, chunks)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_perf_chunk(files)]
        else:
            parts = [_scan_perf_chunk(files)]
    finally:
        _PERF_SCAN_ROOT = prev_root
    hits: list[str] = []
    for part in parts:
        hits.extend(part)
    return hits, len(files)


def main(argv: list[str]) -> int:
    root = os.path.abspath(argv[1] if len(argv) > 1 else os.path.join(os.path.dirname(__file__), "../.."))
    hits, count = scan(root)
    for hit in hits:
        print(hit)
    if hits:
        print(f"perf source guard: {len(hits)} hits in {count} files; a reviewed exception carries "
              "`// perf-gate-ok: <reason>` on the line or the line above it", file=sys.stderr)
        return 1
    print(f"perf source guard: {count} files, no hits")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
