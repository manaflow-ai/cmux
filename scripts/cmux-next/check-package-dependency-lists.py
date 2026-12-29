#!/usr/bin/env python3
"""Keep Package.swift's hot dependency lists one entry per line and sorted.

Nearly every new CmuxNext module adds itself to the CmuxNextAppTests
dependencies. While that list was a few long lines that every pull request
appended to, two pull requests adding different modules always conflicted
(2026-10-20: #21480, #21487, #21284, #21568, #20945 and #21921 were each
CONFLICTING again within about twenty minutes of a clean rebase). GitHub runs
no merge drivers, so the fix is the layout: with one entry per line, sorted,
each with a trailing comma, two additions land on different lines and merge
cleanly unless they are neighbours in the sort order.

A list opts in with this marker on its opening line:

    dependencies: [  // sorted: scripts/cmux-next/check-package-dependency-lists.py

and the targets in REQUIRED must carry it. Every target's `dependencies:` list with more than one entry carries it
too (2026-11-07: a replay of a week of base merges found 25 conflicted merges of Package.swift, each on a one-line
`dependencies: [...]` array two pull requests had both appended to); `--fix` lays an unmarked one out this way. A
one-entry list may stay inline (`["X"]`). Inside a marked list every line is
one complete entry ending in a comma, or a `//` comment line, which belongs to
the entry below it and moves with it. Entries sort by their text: target names
("...") before products (.product(...)), each alphabetically.

Also: every target declares the local targets it imports. A source file of target T that writes
`import X`, where X is another target of this package, needs X in T's `dependencies`. Without it SwiftPM
still builds X (it is in T's closure through another target), but an incremental build does not know T
uses X: when X's interface changed (Mutex.withLock gained call-site arguments, 2026-10-24),
CmuxNextDaemonTests' RetryWakeFolderTests.swift was not recompiled and its object linked against the old
symbol, on the fleet's Linux pool and on a warm macOS slot.
And a target that imports another package's product (`import CmuxVisibleRowsTesting`) links it through
its dependencies: a `.product(...)` entry of its own or of a local target it reaches. Without one the build
fails at link time ("Undefined symbols", pr-pipeline-mac on feat-cmux-next after #46277). The imports undeclared before this check landed
are listed in IMPORT_BASELINE (each one is debt: declare it, or stop importing it, and drop its line); a new
one fails.

Usage: scripts/cmux-next/check-package-dependency-lists.py [--fix] [--fix-imports] [--json] [PACKAGE_SWIFT]
  --fix          rewrite each marked list in canonical order (a merge resolution that
                 kept both sides' lines in any order becomes canonical), and lay out each
                 unmarked list of more than one entry as a marked one
  --fix-imports  declare each new undeclared import in its target's dependencies: a marked list
                 gets the entry in sorted order; any other list gets it and is then laid out as a
                 marked list (a target with no list gets an inline `["X"]`)
  --json         print {"problems": [...], "missing": [{"target", "module"}]} on stdout

The pre-push gate (scripts/cmux-next/prepush-gate.py) runs this check on a push that changes the CmuxNext
package, and cmux-next-package-deps-heal.yml runs it after every feat-cmux-next push, which a direct push
reaches without a hook: on a red it opens a pull request made with --fix-imports (2026-10-29: a63986a4 and
e875485c each added a test import its target did not declare, straight to the branch, and "Package
dependency lists sorted" was red on every pull request after them until #27173 and #27219).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# The masker: beside this file first (the pre-push hook's installed copy, install-git-hooks.sh and refresh_checks.py put
# it there, so a push cannot change how its own imports are read), else the repository's scripts/.
sys.path[:0] = [str(Path(__file__).resolve().parent), str(ROOT / "scripts")]
from swift_source_mask import mask_swift_source  # noqa: E402
DEFAULT_MANIFEST = ROOT / "Packages/macOS/CmuxNext/Package.swift"
MARKER = "// sorted: scripts/cmux-next/check-package-dependency-lists.py"
REQUIRED = ("CmuxNextAppTests",)

# Imports that were undeclared when the import check landed (2026-10-24): "Target: Module". Shrink only.
# CmuxNextBridge's Design import is a ui edge from a domain target (architecture-layers.json): declaring it
# would add a layer_hard edge, so its fix is to stop importing Design, not to declare it.
IMPORT_BASELINE = frozenset((
    "CmuxNextActionsTests: CmuxNextWakeups",
    "CmuxNextApp: CmuxNextFileGrid",
    "CmuxNextBridge: CmuxNextDesign", "CmuxNextBridge: CmuxNextWakeups",
    "CmuxNextControlTests: CmuxNextDesign",
    "CmuxNextPaletteTests: CmuxNextDesign",
) + tuple(f"CmuxNextAppTests: {module}" for module in (
    "CmuxNextAccounts", "CmuxNextAgentActivity", "CmuxNextBookmarks",
    "CmuxNextBrowser", "CmuxNextCodeRouter", "CmuxNextControl", "CmuxNextDesignTokens",
    "CmuxNextDevices", "CmuxNextErrorJournal", "CmuxNextHostPressure", "CmuxNextIcons",
    "CmuxNextPopups", "CmuxNextRemoteBrowser", "CmuxNextRemoteLocalhost", "CmuxNextRemoteView",
    "CmuxNextResources", "CmuxNextSettingsWindow",
    "CmuxNextTerminal")))
TARGET = re.compile(r'^\s*\.(target|testTarget|executableTarget)\(\s*$')
IMPORT = re.compile(r"^\s*(@\w+(\([^)]*\))?\s+)*((public|package|internal|private|fileprivate)\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(\w+)")

OPEN = re.compile(r"^(\s*)dependencies: \[\s*" + re.escape(MARKER) + r"\s*$")
NAME = re.compile(r'^\s*name: "([^"]+)",\s*$')


class ListError(Exception):
    pass


def entries_of(lines: list[str], start: int) -> tuple[list[tuple[list[str], str]], int]:
    """Parse the marked list opening at `start`: ([(comments, entry)], closing line index)."""
    entries: list[tuple[list[str], str]] = []
    comments: list[str] = []
    i = start + 1
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if stripped in ("]", "],"):
            if comments:
                raise ListError(f"line {i + 1}: a comment ends the list instead of preceding an entry")
            return entries, i
        if not stripped:
            raise ListError(f"line {i + 1}: blank line inside a sorted list")
        if stripped.startswith("//"):
            comments.append(line)
        elif "//" in stripped:
            raise ListError(f"line {i + 1}: put the comment on its own line above the entry: {stripped}")
        elif not stripped.endswith(","):
            raise ListError(f"line {i + 1}: an entry must end in a comma: {stripped}")
        elif stripped.count("(") != stripped.count(")") or stripped.count('"') % 2:
            raise ListError(f"line {i + 1}: an entry must be complete on its own line: {stripped}")
        elif top_level_commas(stripped) != 1:
            raise ListError(f"line {i + 1}: one entry per line: {stripped}")
        else:
            entries.append((comments, line))
            comments = []
        i += 1
    raise ListError(f"line {start + 1}: the list never closes")


def top_level_commas(entry: str) -> int:
    """Commas outside string literals and parentheses: 1 for one entry with its trailing comma."""
    count = depth = 0
    quoted = False
    for char in entry:
        if char == '"':
            quoted = not quoted
        elif quoted:
            continue
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        elif char == "," and depth == 0:
            count += 1
    return count


def key(entry: str) -> str:
    return entry.strip()


def target_name(lines: list[str], start: int) -> str | None:
    for i in range(start - 1, max(start - 6, -1), -1):
        match = NAME.match(lines[i])
        if match:
            return match.group(1)
    return None


def split_entries(inside: str) -> list[tuple[list[str], str]] | None:
    """The entries of an array's inside text as [(comment lines above it, entry text)], None when it cannot be laid
    out one per line as written (a block comment, or a comment after the last entry). A `//` comment on its own line
    belongs to the entry below it; one after an entry on that entry's line belongs to that entry."""
    entries: list[tuple[list[str], str]] = []
    comments: list[str] = []
    i, line_has_entry = 0, False
    while i < len(inside):
        char = inside[i]
        if char == "\n":
            line_has_entry = False
            i += 1
        elif char.isspace() or char == ",":
            i += 1
        elif inside.startswith("/*", i):
            return None
        elif inside.startswith("//", i):
            end = inside.find("\n", i)
            end = len(inside) if end < 0 else end
            comment = inside[i:end].strip()
            if line_has_entry:  # trailing: it describes the entry before it on this line
                entries[-1][0].append(comment)
            else:
                comments.append(comment)
            i = end
        else:
            start, depth = i, 0
            while i < len(inside):
                char = inside[i]
                if char == '"':
                    i += 1
                    while i < len(inside) and inside[i] != '"':
                        i += 2 if inside[i] == "\\" else 1
                elif char in "([":
                    depth += 1
                elif char in ")]":
                    depth -= 1
                elif depth == 0 and (char in ",\n" or inside.startswith("//", i)):
                    break
                i += 1
            entry = inside[start:i].strip()
            if "\n" in entry:
                return None
            entries.append((comments, entry))
            comments, line_has_entry = [], True
    return None if comments else entries


def unmarked_lists(text: str, _code: str | None = None) -> list[tuple[str, int, int]]:
    """(target, index of `[`, index of `]`) for each target's `dependencies:` array with more than one entry that does
    not carry the marker and starts its own line, the ones mark_lists lays out one per line."""
    code = without_comments(text) if _code is None else _code
    found = []
    for name, (_, open_at, close_at) in target_spans(text, _code=code).items():
        span = argument(code, open_at, close_at, "dependencies")
        if span is None:
            continue
        bracket, end = span
        line_start = text.rfind("\n", 0, bracket) + 1
        line_end = text.find("\n", bracket)
        if OPEN.match(text[line_start:line_end]) or not re.fullmatch(r"\s*dependencies:\s*\[", text[line_start:bracket + 1]):
            continue
        entries = split_entries(text[bracket + 1:end])
        if entries is not None and len(entries) > 1:
            found.append((name, bracket, end))
    return found


def mark_lists(text: str) -> str:
    """TEXT with every list unmarked_lists finds rewritten as a marked list: one entry per line, sorted, each with a
    trailing comma, its comments on their own lines above it. A dependency list's order means nothing to SwiftPM."""
    for _, bracket, end in sorted(unmarked_lists(text), key=lambda found: -found[1]):
        line_start = text.rfind("\n", 0, bracket) + 1
        indent = text[line_start:bracket][:len(text[line_start:bracket]) - len(text[line_start:bracket].lstrip())]
        merged: dict[str, list[str]] = {}  # an entry written twice is one entry, its comments kept
        for comments, entry in split_entries(text[bracket + 1:end]) or []:
            merged.setdefault(entry, []).extend(comments)
        entries = sorted(((comments, entry) for entry, comments in merged.items()), key=lambda pair: pair[1] + ",")
        body = "".join("".join(f"\n{indent}    {comment}" for comment in comments) + f"\n{indent}    {entry},"
                       for comments, entry in entries)
        text = text[:line_start] + f"{indent}dependencies: [ {MARKER}" + body + f"\n{indent}]" + text[end + 1:]
    return text


def check(text: str, fix: bool) -> tuple[list[str], str]:
    # Reported with fix too, as what it repaired (package_deps_heal.py names those in its pull request).
    problems = [f"{name}: its dependencies list has more than one entry: put one per line, sorted, under the "
                f"marker `{MARKER}` (run with --fix)" for name, _, _ in unmarked_lists(text)]
    if fix:
        text = mark_lists(text)
    lines = text.split("\n")
    marked: set[str] = set()
    out: list[str] = []
    i = 0
    while i < len(lines):
        out.append(lines[i])
        if not OPEN.match(lines[i]):
            i += 1
            continue
        name = target_name(lines, i) or f"line {i + 1}"
        marked.add(name)
        try:
            entries, close = entries_of(lines, i)
        except ListError as error:
            problems.append(f"{name}: {error}")
            i += 1
            continue
        seen: set[str] = set()
        for _, entry in entries:
            if key(entry) in seen:
                problems.append(f"{name}: duplicate entry {key(entry)}")
            seen.add(key(entry))
        indent = {len(entry) - len(entry.lstrip()) for _, entry in entries}
        if len(indent) > 1:
            problems.append(f"{name}: entries are not all indented alike")
        ordered = sorted(entries, key=lambda pair: key(pair[1]))
        if ordered != entries:
            problems.append(f"{name}: entries are not sorted (run with --fix)")
        for comments, entry in ordered if fix else entries:
            out.extend(comments)
            out.append(entry)
        out.append(lines[close])
        i = close + 1
    for name in REQUIRED:
        if name not in marked:
            problems.append(f"{name}: its dependencies list lacks the marker `{MARKER}`")
    return problems, "\n".join(out)


_CLOSING_TOK = re.compile(r'["(\[\])]|//')
_COMMENT_TOK = re.compile(r'"|//|/\*')
_BLOCK_COMMENT_TOK = re.compile(r'/\*|\*/')
_NON_NEWLINE = re.compile(r'[^\n]')
_TARGET_CALL = re.compile(r'\.(target|testTarget|executableTarget)\(')
_NAME_ARG = re.compile(r'name:\s*"([^"]+)"')
_ARG_SCAN_CACHE: dict[str, re.Pattern[str]] = {}


def closing(text: str, start: int) -> int:
    """Index of the bracket that closes the `(` or `[` at START, skipping string literals and `//` comments;
    -1 when it never closes."""
    pairs = {"(": ")", "[": "]"}
    stack = [pairs[text[start]]]
    i = start + 1
    n = len(text)
    while i < n:
        match = _CLOSING_TOK.search(text, i)
        if match is None:
            return -1
        tok = match.group(0)
        i = match.start()
        if tok == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
            i += 1
        elif tok == "//":
            newline = text.find("\n", i)
            i = n if newline < 0 else newline
        elif tok in pairs:
            stack.append(pairs[tok])
            i += 1
        else:
            if tok != stack.pop():
                return -1
            if not stack:
                return i
            i += 1
    return -1


def without_comments(text: str) -> str:
    """TEXT with its `//` and (nested) `/* */` comments blanked to spaces, newlines kept, so every index still points
    at the same character; string literals are left as they are."""
    if "//" not in text and "/*" not in text:
        return text
    parts: list[str] = []
    last = 0
    i = 0
    n = len(text)
    while i < n:
        match = _COMMENT_TOK.search(text, i)
        if match is None:
            break
        tok = match.group(0)
        pos = match.start()
        if tok == '"':
            i = pos + 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
            i += 1
        elif tok == "//":
            end = text.find("\n", pos)
            end = n if end < 0 else end
            parts.append(text[last:pos])
            parts.append(" " * (end - pos))
            last = i = end
        else:
            depth = 1
            i = pos + 2
            while i < n and depth:
                bm = _BLOCK_COMMENT_TOK.search(text, i)
                if bm is None:
                    i = n
                    break
                if bm.group(0) == "/*":
                    depth += 1
                else:
                    depth -= 1
                i = bm.end()
            parts.append(text[last:pos])
            parts.append(_NON_NEWLINE.sub(" ", text[pos:i]))
            last = i
    if last == 0:
        return text
    parts.append(text[last:])
    return "".join(parts)


def target_spans(text: str, _code: str | None = None) -> dict[str, tuple[str, int, int]]:
    """{name: (kind, the index of its `(`, the index of the `)` that closes it)} for each target the manifest
    declares (`.target(`, `.testTarget(`, `.executableTarget(`), its arguments on that line or on the next ones
    (review of 6e507c72: `.target(name: "CmuxNextMallocZone")` on one line was never read). A `.target(name:)`
    inside another target's call is a dependency, not a declaration; a `//` or `/* */` comment declares nothing
    (review of c9beb1af: a commented-out duplicate after the real one replaced its span)."""
    text = without_comments(text) if _code is None else _code
    spans = {}
    inside = -1  # the end of the last target's call: a match before it is nested in that call
    for match in _TARGET_CALL.finditer(text):
        open_at = match.end() - 1
        if open_at < inside:
            continue
        close_at = closing(text, open_at)
        if close_at < 0:
            continue
        name = _NAME_ARG.search(text, open_at, close_at)
        if name:
            spans[name.group(1)] = (match.group(1), open_at, close_at)
            inside = close_at
    return spans


def argument(text: str, open_at: int, close_at: int, label: str) -> tuple[int, int] | None:
    """(index of the `[` after `LABEL:`, index of its closing `]`) for a top-level argument of the call whose
    parentheses are at OPEN_AT..CLOSE_AT, or None when the call has no such argument."""
    scan = _ARG_SCAN_CACHE.get(label)
    if scan is None:
        scan = re.compile(rf'"|//|[(\[]|{re.escape(label)}:\s*\[')
        _ARG_SCAN_CACHE[label] = scan
    i = open_at + 1
    while i < close_at:
        match = scan.search(text, i, close_at)
        if match is None:
            return None
        tok = match.group(0)
        pos = match.start()
        if tok == '"':
            i = pos + 1
            while i < close_at and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
            i += 1
        elif tok == "//":
            newline = text.find("\n", pos, close_at)
            i = close_at if newline < 0 else newline
        elif tok in ("(", "["):
            i = closing(text, pos) + 1
            if i <= 0:
                return None
        elif pos == 0 or not (text[pos - 1].isalnum() or text[pos - 1] == "_"):
            bracket = match.end() - 1
            end = closing(text, bracket)
            return (bracket, end) if end > 0 else None
        else:
            i = match.end()
    return None


def top_level_strings(text: str, open_at: int, close_at: int) -> list[str]:
    """The string-literal entries of the array at OPEN_AT..CLOSE_AT: not strings inside a call such as
    `.product(name: "X", package: "X")`, and not comments."""
    found, i = [], open_at + 1
    while i < close_at:
        char = text[i]
        if char == '"':
            end = text.index('"', i + 1)
            found.append(text[i + 1:end])
            i = end + 1
        elif text.startswith("//", i):
            newline = text.find("\n", i)
            i = close_at if newline < 0 else newline
        elif char in "([":
            i = closing(text, i) + 1 or close_at
        else:
            i += 1
    return [name for name in found if re.fullmatch(r"[A-Za-z0-9_]+", name)]


def manifest_targets(text: str, _code: str | None = None,
                     _spans: dict[str, tuple[str, int, int]] | None = None) -> dict[str, tuple[str, set[str], str | None]]:
    """{name: (kind, the local target names in its dependencies, its `path:` or None)} from the manifest text. The
    dependencies are the string entries of the target's own `dependencies:` array, matched bracket for bracket (a
    regex up to the next `]` read a following `resources:` list as dependencies). Comments are blanked first: a
    `/* dependencies: ["X"] */` declares nothing (review of 3f01de17)."""
    code = without_comments(text) if _code is None else _code
    spans = target_spans(code, _code=code) if _spans is None else _spans
    targets = {}
    for name, (kind, open_at, close_at) in spans.items():
        text = code
        span = argument(text, open_at, close_at, "dependencies")
        declared = set(top_level_strings(text, span[0], span[1])) if span else set()
        if span:
            # `.target(name: "X")`, the form that tells a target from a product of the same name.
            declared |= set(re.findall(r'\.target\(\s*name:\s*"([A-Za-z0-9_]+)"', text[span[0]:span[1]]))
        path = re.search(r'path:\s*"([^"]+)"', text[open_at:close_at])
        targets[name] = (kind, declared, path.group(1) if path else None)
    return targets


# Prefilter regex: omitting leading \b lets CPython SRE use fast C literal search for b"import" (superset, exact check follows).
_RAW_IMPORT_MOD_B = re.compile(rb"import[\t\x0b\x0c\r ]+(?:(?:typealias|struct|class|enum|protocol|let|var|func)[\t\x0b\x0c\r ]+)?([A-Za-z0-9_]+)")
_SCAN_INTERESTING_B: dict[str, tuple[frozenset[bytes], frozenset[str]]] = {}


def _swift_files_in(folder: Path) -> list[str]:
    if not folder.is_dir():
        return []
    out: list[str] = []
    stack = [os.fspath(folder)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name.endswith(".swift"):
                            out.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass
    out.sort()
    return out


def _scan_import_chunk(items: list[tuple[str, str]]) -> list[tuple[str, str]]:
    hits: list[tuple[str, str]] = []
    interesting_map = _SCAN_INTERESTING_B
    for target_name, path in items:
        want_b, want_s = interesting_map[target_name]
        try:
            with open(path, "rb") as handle:
                raw_b = handle.read()
        except OSError:
            continue
        if b"import" not in raw_b:
            continue
        if b"/*" not in raw_b:
            if not (set(_RAW_IMPORT_MOD_B.findall(raw_b)) & want_b):
                continue
        elif not any(mod in raw_b for mod in want_b):
            continue
        raw = raw_b.decode("utf-8", errors="replace")
        if "\r" in raw:
            raw = raw.replace("\r\n", "\n").replace("\r", "\n")
        # Comments and string contents masked: a test's golden source that says `import X` imports nothing.
        for line in mask_swift_source(raw).split("\n"):
            match = IMPORT.match(line)
            if match:
                mod = match.group(5)
                if mod in want_s:
                    hits.append((target_name, mod))
    return hits


def _scan_targets_imports(
    targets: dict[str, tuple[str, set[str], str | None]],
    package_root: Path,
    want_by_target: dict[str, set[str]],
) -> set[tuple[str, str]]:
    items: list[tuple[str, str]] = []
    interesting: dict[str, tuple[frozenset[bytes], frozenset[str]]] = {}
    for name, (kind, _declared, path) in targets.items():
        want = want_by_target.get(name)
        if not want:
            continue
        folder = package_root / (path or (("Tests" if kind == "testTarget" else "Sources") + "/" + name))
        files = _swift_files_in(folder)
        if not files:
            continue
        interesting[name] = (frozenset(m.encode("utf-8") for m in want), frozenset(want))
        for src in files:
            items.append((name, src))
    if not items:
        return set()
    global _SCAN_INTERESTING_B
    _SCAN_INTERESTING_B = interesting
    workers = min(os.cpu_count() or 1, 16)
    try:
        if (len(items) >= 128 and workers >= 2 and sys.platform != "win32"
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_scan_import_chunk", None) is _scan_import_chunk):
            import multiprocessing
            chunk_size = max(64, (len(items) + workers * 4 - 1) // (workers * 4))
            chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    return {hit for group in pool.map(_scan_import_chunk, chunks) for hit in group}
            except (OSError, ValueError):
                pass
        return set(_scan_import_chunk(items))
    finally:
        _SCAN_INTERESTING_B = {}


def undeclared_imports(text: str, package_root: Path,
                       _targets: dict[str, tuple[str, set[str], str | None]] | None = None) -> list[str]:
    """`Target: Module` for each local target a target's sources import without declaring it."""
    targets = manifest_targets(text) if _targets is None else _targets
    want_by_target = {
        name: {module for module in targets if module != name and module not in declared}
        for name, (_kind, declared, _path) in targets.items()
    }
    hits = _scan_targets_imports(targets, package_root, want_by_target)
    return sorted(f"{name}: {module}" for name, module in hits)


PRODUCT = re.compile(r'\.product\(\s*name:\s*"([A-Za-z0-9_]+)",\s*package:\s*"([A-Za-z0-9_.-]+)"')


def _product_tables(
    code: str,
    spans: dict[str, tuple[str, int, int]],
    targets: dict[str, tuple[str, set[str], str | None]],
) -> tuple[dict[str, str], dict[str, set[str]]]:
    packages: dict[str, str] = {}
    direct: dict[str, set[str]] = {}
    for name, (_kind, open_at, close_at) in spans.items():
        span = argument(code, open_at, close_at, "dependencies")
        pairs = PRODUCT.findall(code[span[0]:span[1]]) if span else []
        direct[name] = {product for product, _ in pairs}
        for product, package in pairs:
            packages.setdefault(product, package)
    return packages, direct


def _linked_closure(
    name: str,
    targets: dict[str, tuple[str, set[str], str | None]],
    direct: dict[str, set[str]],
) -> set[str]:
    seen, stack, linked = set(), [name], set()
    while stack:
        current = stack.pop()
        if current in seen or current not in targets:
            continue
        seen.add(current)
        linked |= direct.get(current, set())
        stack.extend(targets[current][1])
    return linked


def unlinked_products(text: str, package_root: Path, _code: str | None = None,
                      _spans: dict[str, tuple[str, int, int]] | None = None,
                      _targets: dict[str, tuple[str, set[str], str | None]] | None = None) -> list[tuple[str, str, str]]:
    """(target, product, package) for each product of another package that a target's sources import while nothing
    in its dependency closure (its own `.product(...)` entries and those of the local targets it reaches) declares
    it. Unlike an undeclared local import, this one does not build: no target in the closure links the product, so
    the test bundle fails at link time with "Undefined symbols" (2026-11-30, #46277: CmuxNextAgentPaneTests
    imported CmuxVisibleRowsTesting; pr-pipeline-mac red on feat-cmux-next). Products are the ones some target of
    this manifest declares; a module no target declares is a system or toolchain module and is not judged."""
    code = without_comments(text) if _code is None else _code
    spans = target_spans(code, _code=code) if _spans is None else _spans
    targets = manifest_targets(code, _code=code, _spans=spans) if _targets is None else _targets
    packages, direct = _product_tables(code, spans, targets)
    external = {product for product in packages if product not in targets}
    if not external:
        return []
    want_by_target = {name: external - _linked_closure(name, targets, direct) for name in targets}
    hits = _scan_targets_imports(targets, package_root, want_by_target)
    return sorted((name, module, packages[module]) for name, module in hits)


def missing_imports(text: str, package_root: Path, found: list[str] | None = None) -> list[tuple[str, str]]:
    """(target, module) for each undeclared import IMPORT_BASELINE does not hold: what --fix-imports declares.
    FOUND is `undeclared_imports(text, package_root)` when the caller has it: the scan reads every source."""
    found = undeclared_imports(text, package_root) if found is None else found
    return [tuple(pair.split(": ", 1)) for pair in found if pair not in IMPORT_BASELINE]


def _scan_manifest_imports(
    text: str,
    package_root: Path,
) -> tuple[list[str], list[tuple[str, str, str]]]:
    """Scan every target's Swift sources once for both undeclared local imports and unlinked external products."""
    code = without_comments(text)
    spans = target_spans(code, _code=code)
    targets = manifest_targets(code, _code=code, _spans=spans)
    packages, direct = _product_tables(code, spans, targets)
    external = {product for product in packages if product not in targets}
    want_by_target: dict[str, set[str]] = {}
    for name, (_kind, declared, _path) in targets.items():
        want = {module for module in targets if module != name and module not in declared}
        if external:
            want |= external - _linked_closure(name, targets, direct)
        want_by_target[name] = want
    hits = _scan_targets_imports(targets, package_root, want_by_target)
    found = sorted(f"{name}: {module}" for name, module in hits if module in targets)
    unlinked = sorted((name, module, packages[module]) for name, module in hits if module in external)
    return found, unlinked


def import_problems(
    text: str,
    package_root: Path,
    found: list[str] | None = None,
    _unlinked: list[tuple[str, str, str]] | None = None,
) -> list[str]:
    if found is None:
        found, unlinked = _scan_manifest_imports(text, package_root)
    elif _unlinked is not None:
        unlinked = _unlinked
    else:
        code = without_comments(text)
        spans = target_spans(code, _code=code)
        targets = manifest_targets(code, _code=code, _spans=spans)
        unlinked = unlinked_products(text, package_root, _code=code, _spans=spans, _targets=targets)
    problems = [f"{target}: imports {module} but does not declare it in its dependencies (an incremental build then "
                f"keeps objects compiled against its old interface). Fix: add \"{module}\" to the dependencies of {target}, "
                "or run scripts/cmux-next/check-package-dependency-lists.py --fix-imports"
                for target, module in missing_imports(text, package_root, found)]
    problems += [f"IMPORT_BASELINE lists {pair}, which is declared or gone now: drop its line"
                 for pair in sorted(IMPORT_BASELINE - set(found))]
    problems += [f"{target}: imports {product} but nothing in its dependencies links it (the build fails with "
                 f"\"Undefined symbols\"). Fix: add .product(name: \"{product}\", package: \"{package}\") to the "
                 f"dependencies of {target}"
                 for target, product, package in unlinked]
    return problems


class FixError(Exception):
    pass


def add_dependency(text: str, target: str, module: str) -> str:
    """TEXT with "MODULE" added to TARGET's own `dependencies:` array (see --fix-imports); FixError when it can't be.
    The array is found bracket for bracket inside the target's call, never by the next `]` on a line."""
    span = target_spans(text).get(target)
    if span is None:
        raise FixError(f"no target named {target}")
    _, open_at, close_at = span
    entry = f'"{module}"'
    code = without_comments(text)  # same indices as TEXT; a commented-out `dependencies:` is not the array
    deps = argument(code, open_at, close_at, "dependencies")
    if deps is None:  # no dependencies yet: one goes right after the name (SwiftPM's argument order)
        name = re.search(r'name:\s*"[^"]+"', code[open_at:close_at])
        end = open_at + name.end()
        if "\n" not in text[open_at:close_at]:  # a one-line call stays on its line
            return text[:end] + f", dependencies: [{entry}]" + text[end:]
        line_start = text.rfind("\n", 0, open_at + name.start()) + 1
        indent = text[line_start:open_at + name.start()]
        if not indent.strip() == "":  # `name:` shares its line with `.target(`: indent one step past it
            indent = " " * (len(indent) - len(indent.lstrip()) + 4)
        rest = text[end:close_at]
        if rest.lstrip().startswith(","):
            comma = end + rest.index(",")
            return text[:comma + 1] + f"\n{indent}dependencies: [{entry}]," + text[comma + 1:]
        return text[:end] + f",\n{indent}dependencies: [{entry}]" + text[end:]
    bracket, end = deps
    line_start = text.rfind("\n", 0, bracket) + 1
    line_end = text.find("\n", bracket)
    if OPEN.match(text[line_start:line_end if line_end >= 0 else len(text)]):
        lines = text.split("\n")
        start = text.count("\n", 0, bracket)
        entries, close = entries_of(lines, start)
        indent = (entries[0][1][:len(entries[0][1]) - len(entries[0][1].lstrip())] if entries
                  else OPEN.match(lines[start]).group(1) + "    ")
        lines.insert(close, f"{indent}{entry},")
        return check("\n".join(lines), fix=True)[1]
    inside = text[bracket + 1:end]
    last = code_end(inside)  # the end of the last entry (or of a trailing comma), before any trailing comment
    if last == 0:  # no entry yet; a comment-only list keeps its comment after the new entry
        return text[:bracket + 1] + entry + (text[bracket + 1:] if inside.strip() else text[end:])
    if "\n" not in inside[last:]:  # the `]` follows the last entry on its line: `"A", "B"]` or `...)]`
        separator = " " if inside[:last].endswith(",") else ", "
        return text[:bracket + 1 + last] + separator + entry + text[bracket + 1 + last:]
    # The `]` on a line of its own: a new line before it, indented like the last entry, after that entry's line (its
    # comment stays with it).
    previous_start = inside.rfind("\n", 0, last) + 1
    previous = inside[previous_start:last]
    indent = previous[:len(previous) - len(previous.lstrip())]
    comma = "" if inside[:last].endswith(",") else ","
    at, line_end = bracket + 1 + last, bracket + 1 + inside.index("\n", last)
    return text[:at] + comma + text[at:line_end] + f"\n{indent}{entry}," + text[line_end:]


def code_end(inside: str) -> int:
    """The index just past the last character of INSIDE that is code, not whitespace or a `//` comment."""
    end = i = 0
    while i < len(inside):
        if inside[i] == '"':
            i += 1
            while i < len(inside) and inside[i] != '"':
                i += 2 if inside[i] == "\\" else 1
            end = i = i + 1
        elif inside.startswith("//", i):
            newline = inside.find("\n", i)
            i = len(inside) if newline < 0 else newline
        else:
            end = i + 1 if not inside[i].isspace() else end
            i += 1
    return min(end, len(inside))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--fix", action="store_true")
    parser.add_argument("--fix-imports", action="store_true")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("manifest", nargs="?", type=Path, default=DEFAULT_MANIFEST)
    args = parser.parse_args()
    # With --json, stdout is exactly one JSON object: what a fixer did goes to stderr.
    human = sys.stderr if args.json else sys.stdout
    text = args.manifest.read_text(encoding="utf-8")
    problems, fixed = check(text, args.fix)
    if args.fix:
        if fixed != text:
            args.manifest.write_text(fixed, encoding="utf-8")
            print(f"sorted the dependency lists in {args.manifest}", file=human)
        problems, _ = check(fixed, False)
        text = fixed
    package_tree = (args.manifest.parent / "Sources").is_dir()  # a package tree, not a bare manifest (the tests' --fix runs)
    # One scan of every source per manifest text: `missing`, undeclared imports and unlinked products all come from it.
    found, unlinked = _scan_manifest_imports(text, args.manifest.parent) if package_tree else ([], [])
    missing = missing_imports(text, args.manifest.parent, found)
    if args.fix_imports and missing:
        declared = text
        for target, module in missing:
            try:
                declared = add_dependency(declared, target, module)
                print(f"declared {module} in the dependencies of {target}", file=human)
            except (FixError, ListError) as error:
                print(f"{args.manifest}: could not declare {module} in {target}: {error}", file=sys.stderr)
        declared = check(declared, True)[1]  # a list that now holds two entries goes one per line
        args.manifest.write_text(declared, encoding="utf-8")
        text = declared
        problems, _ = check(text, False)
        found, unlinked = _scan_manifest_imports(text, args.manifest.parent)
        missing = missing_imports(text, args.manifest.parent, found)
    if package_tree:
        problems += import_problems(text, args.manifest.parent, found, _unlinked=unlinked)
    if args.json:
        print(json.dumps({"problems": problems, "missing": [{"target": t, "module": m} for t, m in missing]}))
    for problem in problems:
        print(f"{args.manifest}: {problem}", file=sys.stderr)
    if problems:
        print("One dependency per line, sorted, trailing comma; `--fix` sorts a list.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
