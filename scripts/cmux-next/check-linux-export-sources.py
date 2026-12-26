#!/usr/bin/env python3
"""check-linux-export-sources.py: every type the Linux action exporter's files use is in a file it compiles.

The Linux action exporter (scripts/cmux-next/regenerate-action-exports-linux.sh) compiles only the files
Packages/macOS/CmuxNext/LinuxActionExports/sources.txt lists. When a listed file starts using a type declared
in an unlisted file, the Linux build breaks, and every pull request's "cmux-next generated files" then hands
over to a Mac ("Mac fallback", 12-15 Mac minutes each). #62325 added RustDeepLink.swift and
ActionCatalogRust.swift without listing them; the Linux exporter failed from then on (run 46211975037,
"cannot find 'RustDeepLink' in scope") and #65846 listed only the first.

This reads the sources the way the Linux build sees them: `#if` branches are taken for Linux
(canImport(AppKit|UIKit|SwiftUI|Darwin|os|...) and os(macOS|iOS) are false, os(Linux) and
CMUX_LINUX_EXPORT true; an unknown condition keeps both branches). It flags a top-level type that a listed
file names and only an unlisted file declares, a member that a listed file reads (`.name`) and only an
unlisted file's extension of a listed type declares, and a listed file that does not exist. The type check
alone cannot see a missing member: #76650 moved ActionID.isPaletteOnly into ActionID+PaletteOnly.swift,
ContextMenuCatalog.swift read it, and the Linux exporter failed from then on ("value of type 'ActionID'
has no member 'isPaletteOnly'", base autofix run 48461431854). No Swift toolchain needed: this runs in
the guards.

Usage: check-linux-export-sources.py [--sources | --modules] [PACKAGE_DIR]   (default Packages/macOS/CmuxNext)
  --sources   the CmuxNextActions files the exporter compiles
  --modules   the files of this package's other modules they need, as MODULE/FILE
"""
from __future__ import annotations

import os
import pathlib
import re
import sys

LINUX_FALSE_IMPORTS = frozenset({
    "AppKit", "UIKit", "SwiftUI", "Darwin", "os", "Cocoa", "Carbon", "ObjectiveC",
    "CoreGraphics", "QuartzCore", "Combine", "IOKit", "CoreServices", "WebKit",
})
LINUX_TRUE_IMPORTS = frozenset({"Foundation", "Glibc", "FoundationEssentials"})
DECL = re.compile(
    r"^(?:(?:public|internal|package|fileprivate|private|nonisolated|final|indirect|open)\s+|@\w+(?:\([^)]*\))?\s+)*"
    r"(?:enum|struct|class|actor|protocol|typealias)\s+([A-Z]\w*)",
    re.M,
)
EXTENSION = re.compile(
    r"^(?:(?:public|internal|package|fileprivate|private|nonisolated)\s+|@\w+(?:\([^)]*\))?\s+)*"
    r"extension\s+([A-Z]\w*)",
    re.M,
)
# A member an extension declares: a stored or computed property, a function or an enum case.
MEMBER = re.compile(
    r"^\s*(?:(?:public|internal|package|fileprivate|private|nonisolated|static|final|override|"
    r"mutating|@\w+(?:\([^)]*\))?)\s+)*(?:var|let|func|case)\s+`?(\w+)",
    re.M,
)
_CAN_IMPORT_RE = re.compile(r"canImport\((\w+)\)")
_OS_RE = re.compile(r"os\((\w+)\)")
_BRACE_RE = re.compile(r"[{}]")
_IDENT_RE = re.compile(r"\w+")
_DOT_IDENT_RE = re.compile(r"\.(\w+)\b")


def _extension_top_level_body(text: str, start: int) -> str:
    """Top-level text inside the `{ ... }` block starting at `start` (nested `{...}` dropped)."""
    flat_parts: list[str] = []
    depth = 0
    seg_start = start + 1
    for bm in _BRACE_RE.finditer(text, start):
        if bm.group(0) == "{":
            if depth == 1:
                flat_parts.append(text[seg_start:bm.start()])
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                flat_parts.append(text[seg_start:bm.start()])
                break
            if depth == 1:
                seg_start = bm.end()
    else:
        if depth == 1:
            flat_parts.append(text[seg_start:])
    return "".join(flat_parts)


def _extract_extensions(text: str) -> list[tuple[str, list[str]]]:
    """All top-level `(type_name, [member_names])` extensions in `text` in source order."""
    if "extension" not in text:
        return []
    out: list[tuple[str, list[str]]] = []
    for m in EXTENSION.finditer(text):
        start = text.find("{", m.end())
        if start < 0:
            continue
        names = MEMBER.findall(_extension_top_level_body(text, start))
        if names:
            out.append((m.group(1), names))
    return out


def extension_members(text, types):
    """{member: type} for the members `text`'s extensions of `types` declare (top-level extensions only)."""
    if "extension" not in text:
        return {}
    found = {}
    for m in EXTENSION.finditer(text):
        typ = m.group(1)
        if typ not in types:
            continue
        start = text.find("{", m.end())
        if start < 0:
            continue
        for name in MEMBER.findall(_extension_top_level_body(text, start)):
            found.setdefault(name, typ)
    return found


def atom(cond):
    """True/False for Linux, None when unknown."""
    cond = cond.strip()
    while cond.startswith("(") and cond.endswith(")"):
        cond = cond[1:-1].strip()
    if cond.startswith("!"):
        v = atom(cond[1:])
        return None if v is None else not v
    if "||" in cond or "&&" in cond:
        op = "||" if "||" in cond else "&&"
        vals = [atom(p) for p in cond.split(op)]
        if op == "||":
            return True if True in vals else (None if None in vals else False)
        return False if False in vals else (None if None in vals else True)
    m = _CAN_IMPORT_RE.fullmatch(cond)
    if m:
        name = m.group(1)
        return False if name in LINUX_FALSE_IMPORTS else (True if name in LINUX_TRUE_IMPORTS else None)
    m = _OS_RE.fullmatch(cond)
    if m:
        return m.group(1) == "Linux"
    if cond == "CMUX_LINUX_EXPORT":
        return True
    if cond in {"DEBUG", "true"}:
        return None if cond == "DEBUG" else True
    if cond == "false":
        return False
    return None


def linux_view(text):
    """The text with the `#if` branches Linux never compiles removed (unknown conditions keep both)."""
    if "#if" not in text:
        if "//" not in text:
            return "\n".join(text.splitlines())
        return "\n".join(line.split("//", 1)[0] if "//" in line else line for line in text.splitlines())
    out, stack = [], []  # stack of [taking_this_branch, any_branch_taken, unknown]
    for line in text.splitlines():
        s = line.strip()
        live = all(f[0] for f in stack)
        if s.startswith("#if "):
            v = atom(s[4:])
            stack.append([v is not False, v is True, v is None])
            continue
        if s.startswith("#elseif ") and stack:
            f = stack[-1]
            v = atom(s[8:])
            f[0] = f[2] or (not f[1] and v is not False)
            f[1] = f[1] or v is True
            f[2] = f[2] or v is None
            continue
        if s == "#else" and stack:
            f = stack[-1]
            f[0] = f[2] or not f[1]
            continue
        if s.startswith("#endif") and stack:
            stack.pop()
            continue
        if live:
            out.append(line.split("//", 1)[0] if "//" in line else line)
    return "\n".join(out)


def read_listed(pkg):
    return [l.strip() for l in (pkg / "LinuxActionExports/sources.txt").read_text().splitlines()
            if l.strip() and not l.strip().startswith("#")]


def _iter_swift_files(src: pathlib.Path) -> list[tuple[str, str]]:
    """Sorted `(posix_rel, abs_path)` of `.swift` files under `src`, without following dir symlinks."""
    top = str(src)
    if not os.path.isdir(top):
        return []
    found: list[tuple[str, str]] = []
    stack: list[tuple[str, str]] = [(top, "")]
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
                        if not entry.is_symlink():
                            stack.append((entry.path, rel))
                    elif name.endswith(".swift"):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        found.append((rel, entry.path))
        except OSError:
            continue
    found.sort(key=lambda item: item[0])
    return found


class _SourceIndex:
    """Per-file parsed facts under `src`, read from disk at most once across closure iterations."""

    def __init__(self, src: pathlib.Path) -> None:
        self.src = src
        self.all_swift = _iter_swift_files(src)
        self._raw: dict[str, str] = {}
        self._linux: dict[str, str] = {}
        self._raw_decls: dict[str, list[str]] = {}
        self._linux_decls: dict[str, list[str]] = {}
        self._linux_members: dict[str, list[str]] = {}
        self._extensions: dict[str, list[tuple[str, list[str]]]] = {}
        self._words: dict[str, set[str]] = {}
        self._dot_words: dict[str, set[str]] = {}

    def raw(self, rel: str, abs_path: str | None = None) -> str:
        text = self._raw.get(rel)
        if text is None:
            path = abs_path if abs_path is not None else str(self.src / rel)
            with open(path, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
            self._raw[rel] = text
        return text

    def linux(self, rel: str, abs_path: str | None = None) -> str:
        lv = self._linux.get(rel)
        if lv is None:
            lv = linux_view(self.raw(rel, abs_path))
            self._linux[rel] = lv
        return lv

    def raw_decls(self, rel: str, abs_path: str | None = None) -> list[str]:
        decls = self._raw_decls.get(rel)
        if decls is None:
            decls = DECL.findall(self.raw(rel, abs_path))
            self._raw_decls[rel] = decls
        return decls

    def linux_decls(self, rel: str) -> list[str]:
        decls = self._linux_decls.get(rel)
        if decls is None:
            decls = DECL.findall(self.linux(rel))
            self._linux_decls[rel] = decls
        return decls

    def linux_members(self, rel: str) -> list[str]:
        members = self._linux_members.get(rel)
        if members is None:
            members = MEMBER.findall(self.linux(rel))
            self._linux_members[rel] = members
        return members

    def extensions(self, rel: str, abs_path: str | None = None) -> list[tuple[str, list[str]]]:
        exts = self._extensions.get(rel)
        if exts is None:
            exts = _extract_extensions(self.linux(rel, abs_path))
            self._extensions[rel] = exts
        return exts

    def words(self, rel: str) -> set[str]:
        ws = self._words.get(rel)
        if ws is None:
            ws = set(_IDENT_RE.findall(self.linux(rel)))
            self._words[rel] = ws
        return ws

    def dot_words(self, rel: str) -> set[str]:
        dw = self._dot_words.get(rel)
        if dw is None:
            dw = set(_DOT_IDENT_RE.findall(self.linux(rel)))
            self._dot_words[rel] = dw
        return dw


def _analyse_with_index(index: _SourceIndex, listed):
    src = index.src
    listed_set = set(listed)
    missing = [r for r in listed if not (src / r).is_file()]
    present_listed = sorted({r for r in listed if (src / r).is_file()})
    declared_listed: set[str] = set()
    members_listed: set[str] = set()
    word_users: dict[str, list[str]] = {}
    dot_users: dict[str, list[str]] = {}
    for r in present_listed:
        declared_listed.update(index.linux_decls(r))
        members_listed.update(index.linux_members(r))
        for w in index.words(r):
            word_users.setdefault(w, []).append(r)
        for dw in index.dot_words(r):
            dot_users.setdefault(dw, []).append(r)

    declared_elsewhere: dict[str, str] = {}
    members_elsewhere: dict[str, tuple[str, str]] = {}
    for rel, abs_path in index.all_swift:
        if rel in listed_set:
            continue
        for typ, names in index.extensions(rel, abs_path):
            if typ in declared_listed:
                for name in names:
                    members_elsewhere.setdefault(name, (typ, rel))
        for name in index.raw_decls(rel, abs_path):
            declared_elsewhere.setdefault(name, rel)

    bad = []
    for name, home in sorted(declared_elsewhere.items()):
        if name in declared_listed:
            continue
        users = word_users.get(name)
        if users:
            bad.append((name, home, users))
    bad_members = []
    for name, (typ, home) in sorted(members_elsewhere.items()):
        if name in members_listed:
            continue
        users = dot_users.get(name)
        if users:
            bad_members.append((typ, name, home, users))
    return missing, bad, bad_members


def analyse(src, listed):
    """(missing, bad, bad_members) for LISTED, the files the Linux exporter would compile."""
    return _analyse_with_index(_SourceIndex(src), listed)


def _closure_with_analysis(src, listed):
    index = _SourceIndex(src)
    files = list(listed)
    while True:
        missing, bad, bad_members = _analyse_with_index(index, files)
        file_set = set(files)
        extra = sorted(({home for _, home, _ in bad} | {home for _, _, home, _ in bad_members}) - file_set)
        if not extra:
            return files, missing, bad, bad_members
        files += extra


def closure(src, listed):
    """LISTED plus every unlisted file that declares a type or an extension member a compiled file uses, to a
    fixpoint: the files the Linux exporter compiles. sources.txt is the seed; a file it misses is added here, in CI,
    so a split like #76650's (ActionID.isPaletteOnly moved to ActionID+PaletteOnly.swift) no longer breaks the build."""
    files, _, _, _ = _closure_with_analysis(src, listed)
    return files


IMPORT = re.compile(r"^\s*(?:@\w+\s+)*(?:(?:public|internal|package|private|fileprivate)\s+)?import\s+(\w+)", re.M)


def module_sources(sources, listed):
    """{module: files} for each module of this package (a folder of SOURCES) the compiled files LISTED import: the
    module's files that declare a type they name, and what those files use in turn."""
    index = _SourceIndex(sources / "CmuxNextActions")
    used: dict[str, set[str]] = {}
    for rel in listed:
        for module in IMPORT.findall(index.linux(rel)):
            if (sources / module).is_dir():
                used.setdefault(module, set()).update(index.words(rel))
    found = {}
    for module, words in sorted(used.items()):
        own = _SourceIndex(sources / module)
        seed = [rel for rel, _ in own.all_swift if words.intersection(own.linux_decls(rel))]
        found[module] = sorted(closure(sources / module, seed))
    return found


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    pkg = pathlib.Path(args[0] if args else "Packages/macOS/CmuxNext")
    src = pkg / "Sources/CmuxNextActions"
    listed = read_listed(pkg)
    if "--sources" in sys.argv[1:]:
        print("\n".join(closure(src, listed)))
        return 0
    if "--modules" in sys.argv[1:]:
        for module, files in module_sources(pkg / "Sources", closure(src, listed)).items():
            print("\n".join(f"{module}/{file}" for file in files))
        return 0
    closed, missing, bad, bad_members = _closure_with_analysis(src, listed)
    listed_set = set(listed)
    added = [r for r in closed if r not in listed_set]
    for r in added:
        print(f"::notice file={pkg}/LinuxActionExports/sources.txt::{r} is not listed; the Linux exporter compiles it "
              f"anyway (a listed file uses what it declares)")
    for r in missing:
        print(f"::error file={pkg}/LinuxActionExports/sources.txt::{r} is listed but does not exist")
    for typ, name, home, users in bad_members:
        print(f"::error file={pkg}/LinuxActionExports/sources.txt::{', '.join(users[:3])} use {typ}.{name}, declared "
              f"in {home}, which sources.txt does not list: the Linux action exporter cannot build and base autofix's "
              f"action exports fall back to a Mac. List {home} (or keep the use out of Linux with #if canImport(AppKit)).")
    for name, home, users in bad:
        print(f"::error file={pkg}/LinuxActionExports/sources.txt::{', '.join(users[:3])} use {name}, declared in "
              f"{home}, which sources.txt does not list: the Linux action exporter cannot build and every pull "
              f"request's generated-files check falls back to a Mac. List {home} (or keep the use out of Linux "
              f"with #if canImport(AppKit)).")
    if missing or bad or bad_members:
        return 1
    print(f"Linux action exporter sources: {len(listed)} files, every type and extension member they use is declared in one of them")
    return 0


if __name__ == "__main__":
    sys.exit(main())
