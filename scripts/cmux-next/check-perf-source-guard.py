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
    base = os.path.join(root, SOURCES)
    if not os.path.isdir(base):
        return []
    src_clean = SOURCES.strip("/")
    init_prefix = "" if not src_clean or src_clean == "." else f"{src_clean}/"
    found: list[str] = []
    stack = [(base, init_prefix)]
    while stack:
        cur, rel_prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{rel_prefix}{name}/"))
                        elif name.endswith(".swift"):
                            found.append(f"{rel_prefix}{name}")
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    return found


_PREFILTER_B = re.compile(
    rb"CATransaction\.flush\(|CGWindowListCreateImage|CGDisplayCreateImage|SCScreenshotManager"
    rb"|\.(?:renderSnapshot\(\)|compositedSnapshot\(|childWindowsSnapshot\(|floatingWindowsSnapshot\(\)"
    rb"|writeSnapshot\(to|screenshotImage\(|screenCaptureKitSnapshot\()"
)
_PERF_SCAN_CTX: tuple[str, list[str]] | None = None


def _scan_perf_slice(args: tuple[int, int]) -> list[tuple[int, list[str]]]:
    assert _PERF_SCAN_CTX is not None
    start, stride = args
    root, files = _PERF_SCAN_CTX
    hits: list[tuple[int, list[str]]] = []
    for pos in range(start, len(files), stride):
        rel = files[pos]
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
        found = scan_file(rel, text)
        if found:
            hits.append((pos, found))
    return hits


def scan(root: str) -> tuple[list[str], int]:
    """(hits, files scanned) for the tree at `root`."""
    global _PERF_SCAN_CTX
    files = swift_files(root)
    prev_ctx = _PERF_SCAN_CTX
    _PERF_SCAN_CTX = (root, files)
    try:
        workers = min(os.cpu_count() or 1, 8)
        if (
            len(files) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_perf_slice", None) is _scan_perf_slice
        ):
            slices = [(w, workers) for w in range(workers)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_perf_slice, slices)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_perf_slice((0, 1))]
        else:
            parts = [_scan_perf_slice((0, 1))]
    finally:
        _PERF_SCAN_CTX = prev_ctx
    ordered = [entry for part in parts for entry in part]
    ordered.sort(key=lambda entry: entry[0])
    hits: list[str] = []
    for _, found in ordered:
        hits.extend(found)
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
