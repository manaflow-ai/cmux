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
file names and only an unlisted file declares, and a listed file that does not exist. Linux-visible
ActionID+ extensions belong to the shared action model too. The type check alone cannot see a missing
member such as ActionID.isPaletteOnly. No Swift toolchain needed: this runs in the guards.

Usage: check-linux-export-sources.py [PACKAGE_DIR]   (default Packages/macOS/CmuxNext)
"""
import pathlib
import re
import sys

LINUX_FALSE_IMPORTS = {"AppKit", "UIKit", "SwiftUI", "Darwin", "os", "Cocoa", "Carbon", "ObjectiveC",
                       "CoreGraphics", "QuartzCore", "Combine", "IOKit", "CoreServices", "WebKit"}
DECL = re.compile(r"^(?:(?:public|internal|package|fileprivate|private|nonisolated|final|indirect|open)\s+|@\w+(?:\([^)]*\))?\s+)*"
                  r"(?:enum|struct|class|actor|protocol|typealias)\s+([A-Z]\w*)", re.M)
ACTION_ID_EXTENSION = re.compile(
    r"^(?:(?:public|internal|package|fileprivate|private|nonisolated)\s+)*extension\s+ActionID\b", re.M
)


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


def main():
    pkg = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "Packages/macOS/CmuxNext")
    src = pkg / "Sources/CmuxNextActions"
    listed = [l.strip() for l in (pkg / "LinuxActionExports/sources.txt").read_text().splitlines()
              if l.strip() and not l.strip().startswith("#")]
    listed_set = set(listed)
    missing = [r for r in listed if not (src / r).is_file()]
    seen = {}  # rel -> Linux view
    for r in listed:
        if (src / r).is_file():
            seen[r] = linux_view((src / r).read_text(errors="replace"))
    declared_listed = {n for t in seen.values() for n in DECL.findall(t)}
    declared_elsewhere = {}
    unlisted_action_id_extensions = []
    for f in sorted(src.rglob("*.swift")):
        rel = f.relative_to(src).as_posix()
        if rel in listed_set:
            continue
        swift = f.read_text(errors="replace")
        if f.name.startswith("ActionID+") and ACTION_ID_EXTENSION.search(linux_view(swift)):
            unlisted_action_id_extensions.append(rel)
        for name in DECL.findall(swift):
            declared_elsewhere.setdefault(name, rel)
    bad = []
    for name, home in sorted(declared_elsewhere.items()):
        if name in declared_listed:
            continue
        users = sorted(r for r, t in seen.items() if re.search(r"\b%s\b" % re.escape(name), t))
        if users:
            bad.append((name, home, users))
    for r in missing:
        print(f"::error file={pkg}/LinuxActionExports/sources.txt::{r} is listed but does not exist")
    for rel in unlisted_action_id_extensions:
        print(f"::error file={pkg}/LinuxActionExports/sources.txt::{rel} extends ActionID on Linux. "
              f"List {rel} so the Linux action exporter can compile its members.")
    for name, home, users in bad:
        print(f"::error file={pkg}/LinuxActionExports/sources.txt::{', '.join(users[:3])} use {name}, declared in "
              f"{home}, which sources.txt does not list: the Linux action exporter cannot build and every pull "
              f"request's generated-files check falls back to a Mac. List {home} (or keep the use out of Linux "
              f"with #if canImport(AppKit)).")
    if missing or bad or unlisted_action_id_extensions:
        return 1
    print(f"Linux action exporter sources: {len(listed)} files, every type they use is declared in one of them")
    return 0


if __name__ == "__main__":
    sys.exit(main())
