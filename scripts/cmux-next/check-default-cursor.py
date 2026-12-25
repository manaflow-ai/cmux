#!/usr/bin/env python3
"""DEFAULT-CURSOR: cmux-next's own UI shows the arrow over buttons, rows, chips, tabs and links.

The user (2026-10-30, msg 18087): "change all pointers back to cursor-default". A native macOS
app shows the arrow over its controls; the pointing hand is for links in content the app does not
own (a web page in the browser, a URL in a terminal). Resize, I-beam, drag and zoom cursors stay.

Findings, in tracked files:
  1. Swift sources (not tests) under Packages/macOS and Packages/Shared that names the pointing hand
     (`pointingHand`, `pointerStyle(.link)`), in a file not in the allowlist.
  2. Webview sources under webviews/src (.css, .ts, .tsx; tests excluded) that set
     `cursor: pointer` or the Tailwind `cursor-pointer` utility (a variant such as
     `hover:cursor-pointer` too), in a file not in the allowlist.
  3. An allowlist entry for a file that no longer has a pointer cursor, or no longer exists:
     delete the line, so the list only shrinks.

The allowlist is scripts/cmux-next/pointer-cursor-allowlist.txt, one repo-relative path per
line with a `# reason`; `#` starts a comment.

Usage: check-default-cursor.py [repo-root]
Exit 0 clean, 1 with findings (each names the file and line), 2 on a usage error.
"""
from __future__ import annotations

import multiprocessing
import os
import pathlib
import re
import subprocess
import sys
import threading

ALLOWLIST = "scripts/cmux-next/pointer-cursor-allowlist.txt"
SWIFT_SCOPES = ("Packages/macOS", "Packages/Shared")
WEB_SCOPE = "webviews/src"

SWIFT_POINTER = re.compile(r"\bpointingHand\b|pointerStyle\(\s*\.link\b")
WEB_POINTER = re.compile(r"cursor\s*:\s*[\"']?pointer\b|(?<![\w-])(?:[\w-]+:)*cursor-pointer(?![\w-])")
WEB_TEST = re.compile(r"\.test\.tsx?$")


_LINE_COMMENT_RE = re.compile(r"//.*$")
_BLOCK_COMMENT_RE = re.compile(r"/\*[\s\S]*?\*/")
_NON_NL_RE = re.compile(r"[^\n]")
_CURSOR_ROOT = ""


def _walk_scope(root: pathlib.Path, scope: str, suffixes: tuple[str, ...]) -> list[str]:
    base = root / scope
    if not base.is_dir():
        return []
    scope_clean = scope.rstrip("/")
    init_prefix = "" if not scope_clean or scope_clean == "." else f"{scope_clean}/"
    found: list[str] = []
    stack = [(os.fspath(base), init_prefix)]
    while stack:
        cur, prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{prefix}{entry.name}/"))
                        elif entry.name.endswith(suffixes) and entry.is_file(follow_symlinks=True):
                            found.append(f"{prefix}{entry.name}")
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    return found


def tracked(root: pathlib.Path, scope: str, suffixes: tuple[str, ...]) -> list[str]:
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "--", scope],
                             check=True, capture_output=True, text=True, timeout=60).stdout
        files = [line for line in out.splitlines() if line]
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, FileNotFoundError):
        # Not a git checkout (the guard's self-test): every file on disk.
        return _walk_scope(root, scope, suffixes)
    return [f for f in files if f.endswith(suffixes)]


def _tracked_work(root: pathlib.Path) -> list[tuple[str, bool]]:
    all_scopes = (*SWIFT_SCOPES, WEB_SCOPE)
    swift_prefixes = tuple(scope.rstrip("/") + "/" for scope in SWIFT_SCOPES)
    web_prefix = WEB_SCOPE.rstrip("/") + "/"
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", *all_scopes],
                             check=True, capture_output=True, timeout=60).stdout
        listed = [p for p in out.decode("utf-8", "surrogateescape").split("\0") if p]
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, FileNotFoundError):
        work: list[tuple[str, bool]] = []
        for scope in SWIFT_SCOPES:
            for path in _walk_scope(root, scope, (".swift",)):
                if "/Tests/" not in path:
                    work.append((path, True))
        for path in _walk_scope(root, WEB_SCOPE, (".css", ".ts", ".tsx")):
            if not WEB_TEST.search(path):
                work.append((path, False))
        return work
    swift_work: list[tuple[str, bool]] = []
    web_work: list[tuple[str, bool]] = []
    for path in listed:
        if path.startswith(swift_prefixes):
            if path.endswith(".swift") and "/Tests/" not in path:
                swift_work.append((path, True))
        elif path.startswith(web_prefix):
            if path.endswith((".css", ".ts", ".tsx")) and not WEB_TEST.search(path):
                web_work.append((path, False))
    return swift_work + web_work


def strip_swift_comments(text: str) -> str:
    """Blanks `//` line comments so a doc comment that mentions the hand is not a finding."""
    if "//" not in text:
        return text
    return "\n".join(_LINE_COMMENT_RE.sub("", line) for line in text.split("\n"))


def strip_block_comments(text: str) -> str:
    if "/*" not in text:
        return text
    return _BLOCK_COMMENT_RE.sub(lambda m: _NON_NL_RE.sub(" ", m.group(0)), text)


def _scan_cursor_chunk(chunk: list[tuple[str, bool]]) -> list[tuple[str, list[int]]]:
    root_str = _CURSOR_ROOT
    out: list[tuple[str, list[int]]] = []
    for path, is_swift in chunk:
        with open(os.path.join(root_str, path), "rb") as handle:
            raw_b = handle.read()
        if is_swift:
            if b"pointingHand" not in raw_b and b"pointerStyle(" not in raw_b:
                continue
        else:
            if b"cursor" not in raw_b or b"pointer" not in raw_b:
                continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        text = strip_block_comments(text)
        if is_swift or path.endswith((".ts", ".tsx")):
            text = strip_swift_comments(text)
        pattern = SWIFT_POINTER if is_swift else WEB_POINTER
        lines = [number for number, line in enumerate(text.split("\n"), start=1) if pattern.search(line)]
        if lines:
            out.append((path, lines))
    return out


def hits(root: pathlib.Path) -> dict[str, list[int]]:
    global _CURSOR_ROOT
    work = _tracked_work(root)
    workers = min(os.cpu_count() or 1, 8)
    _CURSOR_ROOT = str(root)
    try:
        if (
            len(work) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_cursor_chunk", None) is _scan_cursor_chunk
        ):
            chunk_size = max(64, (len(work) + workers * 4 - 1) // (workers * 4))
            chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_cursor_chunk, chunks)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_cursor_chunk(work)]
        else:
            parts = [_scan_cursor_chunk(work)]
    finally:
        _CURSOR_ROOT = ""
    found: dict[str, list[int]] = {}
    for part in parts:
        for path, lines in part:
            found.setdefault(path, []).extend(lines)
    return found


def allowlist(root: pathlib.Path) -> list[str]:
    path = root / ALLOWLIST
    if not path.is_file():
        return []
    entries = []
    for line in path.read_text(encoding="utf-8").splitlines():
        entry = line.split("#", 1)[0].strip()
        if entry:
            entries.append(entry)
    return entries


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        print(__doc__, file=sys.stderr)
        return 2
    root = pathlib.Path(argv[1] if len(argv) == 2 else ".").resolve()
    found = hits(root)
    allowed = allowlist(root)
    findings: list[str] = []
    for path, lines in sorted(found.items()):
        if path not in allowed:
            for line in lines:
                findings.append(f"{path}:{line}: pointer cursor in cmux-next UI; use the arrow "
                                f"(no cursor rule), or add the file to {ALLOWLIST} with a reason "
                                f"if it is web or terminal content")
    for entry in allowed:
        if entry not in found:
            findings.append(f"{ALLOWLIST}: {entry} has no pointer cursor (or is gone); delete the line")
    for finding in findings:
        print(finding, file=sys.stderr)
    if findings:
        print(f"check-default-cursor: {len(findings)} finding(s)", file=sys.stderr)
        return 1
    print("check-default-cursor: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
