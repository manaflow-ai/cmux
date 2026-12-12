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

Usage: check-linux-export-sources.py [PACKAGE_DIR]   (default Packages/macOS/CmuxNext)
"""
import pathlib
import re
import sys

LINUX_FALSE_IMPORTS = {"AppKit", "UIKit", "SwiftUI", "Darwin", "os", "Cocoa", "Carbon", "ObjectiveC",
                       "CoreGraphics", "QuartzCore", "Combine", "IOKit", "CoreServices", "WebKit"}
DECL = re.compile(r"^(?:(?:public|internal|package|fileprivate|private|nonisolated|final|indirect|open)\s+|@\w+(?:\([^)]*\))?\s+)*"
                  r"(?:enum|struct|class|actor|protocol|typealias)\s+([A-Z]\w*)", re.M)
EXTENSION = re.compile(r"^(?:(?:public|internal|package|fileprivate|private|nonisolated)\s+|@\w+(?:\([^)]*\))?\s+)*"
                       r"extension\s+([A-Z]\w*)", re.M)
# A member an extension declares: a stored or computed property, a function or an enum case.
MEMBER = re.compile(r"^\s*(?:(?:public|internal|package|fileprivate|private|nonisolated|static|final|override|"
                    r"mutating|@\w+(?:\([^)]*\))?)\s+)*(?:var|let|func|case)\s+`?(\w+)", re.M)


def extension_members(text, types):
    """{member: type} for the members `text`'s extensions of `types` declare (top-level extensions only)."""
    found = {}
    for m in EXTENSION.finditer(text):
        if m.group(1) not in types:
            continue
        start = text.find("{", m.end())
        if start < 0:
            continue
        depth, i = 0, start
        while i < len(text):
            depth += {"{": 1, "}": -1}.get(text[i], 0)
            if depth == 0:
                break
            i += 1
        body = text[start + 1:i]
        # Only the extension's own level: drop nested bodies (function bodies, nested types).
        flat, depth = [], 0
        for ch in body:
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
            elif depth == 0:
                flat.append(ch)
        for name in MEMBER.findall("".join(flat)):
            found.setdefault(name, m.group(1))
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
    m = re.fullmatch(r"canImport\((\w+)\)", cond)
    if m:
        return False if m.group(1) in LINUX_FALSE_IMPORTS else (True if m.group(1) in {"Foundation", "Glibc", "FoundationEssentials"} else None)
    m = re.fullmatch(r"os\((\w+)\)", cond)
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
            out.append(re.sub(r"//.*", "", line))
    return "\n".join(out)


def read_listed(pkg):
    return [l.strip() for l in (pkg / "LinuxActionExports/sources.txt").read_text().splitlines()
            if l.strip() and not l.strip().startswith("#")]


def analyse(src, listed):
    """(missing, bad, bad_members) for LISTED, the files the Linux exporter would compile."""
    listed_set = set(listed)
    missing = [r for r in listed if not (src / r).is_file()]
    seen = {}  # rel -> Linux view
    for r in listed:
        if (src / r).is_file():
            seen[r] = linux_view((src / r).read_text(errors="replace"))
    declared_listed = {n for t in seen.values() for n in DECL.findall(t)}
    declared_elsewhere = {}
    # Every name a listed file declares as a member, whatever the type: a use of one of these is never flagged.
    members_listed = {n for t in seen.values() for n in MEMBER.findall(t)}
    members_elsewhere = {}  # member -> (type, rel)
    for f in sorted(src.rglob("*.swift")):
        rel = f.relative_to(src).as_posix()
        if rel in listed_set:
            continue
        swift = f.read_text(errors="replace")
        for name, typ in extension_members(linux_view(swift), declared_listed).items():
            members_elsewhere.setdefault(name, (typ, rel))
        for name in DECL.findall(swift):
            declared_elsewhere.setdefault(name, rel)
    bad = []
    for name, home in sorted(declared_elsewhere.items()):
        if name in declared_listed:
            continue
        users = sorted(r for r, t in seen.items() if re.search(r"\b%s\b" % re.escape(name), t))
        if users:
            bad.append((name, home, users))
    bad_members = []
    for name, (typ, home) in sorted(members_elsewhere.items()):
        if name in members_listed:
            continue
        users = sorted(r for r, t in seen.items() if re.search(r"\.%s\b" % re.escape(name), t))
        if users:
            bad_members.append((typ, name, home, users))
    return missing, bad, bad_members


def closure(src, listed):
    """LISTED plus every unlisted file that declares a type or an extension member a compiled file uses, to a
    fixpoint: the files the Linux exporter compiles. sources.txt is the seed; a file it misses is added here, in CI,
    so a split like #76650's (ActionID.isPaletteOnly moved to ActionID+PaletteOnly.swift) no longer breaks the build."""
    files = list(listed)
    while True:
        _, bad, bad_members = analyse(src, files)
        extra = sorted({home for _, home, _ in bad} | {home for _, _, home, _ in bad_members} - set(files))
        extra = [h for h in extra if h not in files]
        if not extra:
            return files
        files += extra


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    pkg = pathlib.Path(args[0] if args else "Packages/macOS/CmuxNext")
    src = pkg / "Sources/CmuxNextActions"
    listed = read_listed(pkg)
    if "--sources" in sys.argv[1:]:
        print("\n".join(closure(src, listed)))
        return 0
    missing, bad, bad_members = analyse(src, closure(src, listed))
    added = [r for r in closure(src, listed) if r not in listed]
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
