#!/usr/bin/env bash
# Fails when a CmuxNext module reads a chrome color outside its theme scope
# (plans/cmux-next/data-model.md 6, stage 5 themes).
#
# Rooms, workspaces and terminals can each have their own theme, so a color
# is only right when it is resolved for the view that draws it. Rules, for
# every Swift file under Sources/ except CmuxNextDesign (which implements the
# scopes) and app-scope UI that belongs to no window (listed below):
#   1. Every `Palette.<token>` read sits lexically inside a
#      `performWithTheme { ... }` or `<scope>.perform { ... }` closure, or
#      inside a function or computed property whose declaration line (or the
#      comment line above it) carries the marker `theme-scoped` (a helper its
#      callers only call inside such a closure).
#   2. No `performAsCurrentDrawingAppearance` (it resolves the app theme);
#      use `performWithTheme`.
#   3. No `ThemeStore.shared.tokens` or `ThemeStore.shared.input` and no
#      `ThemeStore.shared.adopt(`: read `themeTokens` / `themeScope`, adopt
#      with `ThemeScope.adopt` or `NSWindow.adoptThemeScope(of:)`.
# Usage: scripts/cmux-next/check-theme-scope.sh [package-root]
set -euo pipefail
root="${1:-$(git rev-parse --show-toplevel)/Packages/macOS/CmuxNext}"
exec python3 - "$root" <<'PY'
from __future__ import annotations

import contextlib
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import threading

root = sys.argv[1]
sources = os.path.join(root, "Sources")

# UI outside every room: the app theme (Ghostty config) is its scope.
APP_SCOPE = (
    "CmuxNextDesign/",
    "CmuxNextOnboarding/",
    "CmuxNextUpdater/",
    "/Demo/",
    "CmuxNextBrowser/Engine/MockBrowserEngine.swift",
    # Feeds ThemeStore from the Ghostty config and resolves room,
    # workspace and terminal specs against it.
    "CmuxNextApp/ThemeBridge.swift",
    "CmuxNextApp/Themes/",
    "CmuxNextApp/Onboarding/",
)
_PRUNE_TOP_DIRS = frozenset(("CmuxNextDesign", "CmuxNextOnboarding", "CmuxNextUpdater"))
_PRUNE_APP_SUBDIRS = frozenset(("Themes", "Onboarding"))

WRAPPERS = re.compile(r"(performWithTheme|\.perform)\s*(\([^)]*\))?\s*\{")
MARKER = "theme-scoped"


_STRIP_TOK = re.compile(r'//|/\*|"""|"')
_NON_NL = re.compile(r"[^\n]+")
_BRACE_TOK = re.compile(r"[{}]")
_PALETTE_RE = re.compile(r"\bPalette\.[a-zA-Z]+")
_APPEARANCE_RE = re.compile(r"performAsCurrentDrawingAppearance")
_THEME_STORE_RE = re.compile(r"ThemeStore\.shared\.(tokens|input|adopt\()")


def _blank_span(chunk):
    if "\n" not in chunk:
        return " " * len(chunk)
    return _NON_NL.sub(lambda m: " " * len(m.group(0)), chunk)


def strip(text):
    """Blanks comments and string literals, keeping offsets and newlines."""
    if "//" not in text and "/*" not in text and '"' not in text:
        return text
    out = []
    last = 0
    i, n = 0, len(text)
    while i < n:
        m = _STRIP_TOK.search(text, i)
        if m is None:
            break
        pos = m.start()
        tok = m.group(0)
        if pos > last:
            out.append(text[last:pos])
        if tok == "//":
            j = text.find("\n", pos + 2)
            j = n if j < 0 else j
            out.append(" " * (j - pos))
            last = i = j
        elif tok == "/*":
            j = text.find("*/", pos + 2)
            j = n if j < 0 else j + 2
            out.append(_blank_span(text[pos:j]))
            last = i = j
        elif tok == '"""':
            j = text.find('"""', pos + 3)
            j = n if j < 0 else j + 3
            out.append(_blank_span(text[pos:j]))
            last = i = j
        else:
            j = pos + 1
            while j < n and text[j] != '"' and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            end = min(j + 1, n)
            out.append(_blank_span(text[pos:end]))
            last = i = end
    if last == 0:
        return text
    if last < n:
        out.append(text[last:])
    return "".join(out)


def matching(code, open_index):
    depth = 0
    for m in _BRACE_TOK.finditer(code, open_index):
        if m.group(0) == "{":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return m.start()
    return len(code)


def scoped_ranges(text, code):
    ranges = []
    for m in WRAPPERS.finditer(code):
        start = m.end() - 1
        ranges.append((start, matching(code, start)))
    lines = text.split("\n")
    offsets = [0]
    for line in lines:
        offsets.append(offsets[-1] + len(line) + 1)
    for index, line in enumerate(lines):
        if MARKER not in line:
            continue
        # The marked declaration: this line, or the next code line.
        target = index
        while target < len(lines) and "{" not in code[offsets[target]:offsets[target + 1]]:
            target += 1
        if target >= len(lines):
            continue
        brace = code.find("{", offsets[target])
        ranges.append((brace, matching(code, brace)))
    return ranges


@contextlib.contextmanager
def _managed_fork_pool(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


def _rg_swift_work(top):
    if not os.path.isdir(top) or shutil.which("rg") is None:
        return None
    cmd = [
        "rg", "--no-config", "--no-ignore", "--hidden", "--case-sensitive", "-a", "-l", "-F", "-0",
        "-g", "*.swift",
        "-g", "!Demo/**", "-g", "!**/Demo/**",
        "-g", "!CmuxNextDesign/**", "-g", "!CmuxNextOnboarding/**", "-g", "!CmuxNextUpdater/**",
        "-g", "!CmuxNextApp/Themes/**", "-g", "!CmuxNextApp/Onboarding/**",
        "-e", "Palette.", "-e", "performAsCurrentDrawingAppearance", "-e", "ThemeStore.shared.",
        "--", ".",
    ]
    try:
        res = subprocess.run(cmd, cwd=top, capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode not in (0, 1):
        return None
    out = []
    for raw_rel in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not raw_rel:
            continue
        rel = raw_rel[2:] if raw_rel.startswith("./") else raw_rel
        if any(part in "/" + rel for part in APP_SCOPE):
            continue
        out.append((rel, os.path.join(top, rel)))
    return out


def _iter_swift_work(top):
    if not os.path.isdir(top):
        return []
    out = []
    stack = [(top, "")]
    while stack:
        cur, rel_cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    rel = f"{rel_cur}/{name}" if rel_cur else name
                    if is_dir:
                        if entry.is_symlink() or name == "Demo":
                            continue
                        if not rel_cur and name in _PRUNE_TOP_DIRS:
                            continue
                        if rel_cur == "CmuxNextApp" and name in _PRUNE_APP_SUBDIRS:
                            continue
                        stack.append((entry.path, rel))
                    elif name.endswith(".swift"):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        if any(part in "/" + rel for part in APP_SCOPE):
                            continue
                        out.append((rel, entry.path))
        except OSError:
            continue
    return out


_THEME_WORK = []


def _scan_theme_slice(bounds):
    start, end = bounds
    work = _THEME_WORK
    out = []
    for i in range(start, end):
        rel, path = work[i]
        try:
            with open(path, "rb") as fh:
                raw = fh.read()
        except OSError:
            continue
        if (
            b"Palette." not in raw
            and b"performAsCurrentDrawingAppearance" not in raw
            and b"ThemeStore.shared." not in raw
        ):
            continue
        text = raw.decode("utf-8")
        code = strip(text)

        def line_of(offset):
            return code.count("\n", 0, offset) + 1

        if "Palette." in code:
            ranges = scoped_ranges(text, code)
            for m in _PALETTE_RE.finditer(code):
                if not any(a < m.start() < b for a, b in ranges):
                    out.append(f"{rel}:{line_of(m.start())}: {m.group(0)} outside performWithTheme (rule 1)")
        if "performAsCurrentDrawingAppearance" in code:
            for m in _APPEARANCE_RE.finditer(code):
                out.append(f"{rel}:{line_of(m.start())}: performAsCurrentDrawingAppearance resolves the app theme; use performWithTheme (rule 2)")
        if "ThemeStore.shared." in code:
            for m in _THEME_STORE_RE.finditer(code):
                out.append(f"{rel}:{line_of(m.start())}: ThemeStore.shared.{m.group(1)} is the app theme; use the view's theme scope (rule 3)")
    return out


work = _rg_swift_work(sources)
if work is None:
    work = _iter_swift_work(sources)
_THEME_WORK = work
problems = []
try:
    n_items = len(work)
    workers = min(os.cpu_count() or 1, 8)
    if (
        n_items >= 256
        and workers >= 2
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and getattr(sys.modules.get(__name__), "_scan_theme_slice", None) is _scan_theme_slice
    ):
        chunk_size = max(128, (n_items + workers * 2 - 1) // (workers * 2))
        slices = [(i, min(i + chunk_size, n_items)) for i in range(0, n_items, chunk_size)]
        try:
            with _managed_fork_pool(workers) as pool:
                for batch in pool.map(_scan_theme_slice, slices):
                    if batch:
                        problems.extend(batch)
        except (OSError, ValueError):
            problems = _scan_theme_slice((0, n_items))
    else:
        problems = _scan_theme_slice((0, n_items))
finally:
    _THEME_WORK = []

for problem in sorted(problems):
    print(problem)
if problems:
    print(f"{len(problems)} unscoped color read(s); see scripts/cmux-next/check-theme-scope.sh")
    sys.exit(1)
PY
