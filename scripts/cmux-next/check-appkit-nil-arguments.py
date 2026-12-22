#!/usr/bin/env python3
"""Fail on a Swift override of an AppKit method that macOS calls with nil, where the override declares it nonnull.

# guard-inputs: Packages/macOS/**/*.swift Packages/Shared/**/*.swift Packages/iOS/**/*.swift

AppKit declares these parameters nonnull, but macOS itself sends nil. A Swift override that takes the parameter as a
nonnull class reads through the nil the first time it asks for the value's type (`is`, `as?`, `type(of:)`), and the
app ends with SIGSEGV in `swift_getObjectType`. Declare the parameter optional (Swift accepts an optional parameter
in an override) and return early on nil, as AppKit does.

  -[NSWindow addChildWindow:ordered:]   macOS 14.0 (23A339): AppKit's text cursor accessory
                                        (-[TUINSCursorUIController updateParentWindowIfNeeded]) sends a nil child when
                                        a window becomes key. cmux NEXT ended at launch on every macOS 14.0 Mac
                                        (NIGHTLY 4700024674801, Tart VM, 2026-12-02).
  -[NSWindow removeChildWindow:]        the same child, taken off again.

Scans tracked Swift under Packages/macOS, Packages/Shared and Packages/iOS (check-appkit-init-traps.py's file list).
A reviewed `// crash-allow: <reason>` on the line or the line above waives a hit.

Usage:
  python3 -I scripts/cmux-next/check-appkit-nil-arguments.py [--root REPO] [--changed-range BASE..TIP] [FILE ...]
"""
from __future__ import annotations

import argparse
import importlib.util
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("appkit_init_traps", HERE / "check-appkit-init-traps.py")
traps = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = traps
_spec.loader.exec_module(traps)

# The method's Swift name, and the parameter type macOS sends nil for.
NIL_FROM_APPKIT = {
    "addChildWindow": "NSWindow",
    "removeChildWindow": "NSWindow",
}
_MODIFIERS = r"(?:(?:public|open|package|internal|fileprivate|private|final|nonisolated|@objc|@MainActor|dynamic)\s+)*"
OVERRIDE = re.compile(
    r"\boverride\s+" + _MODIFIERS + r"func\s+(" + "|".join(NIL_FROM_APPKIT) + r")\s*\(\s*_\s+\w+\s*:\s*([\w.]+)\s*([?!]?)"
)
_NIL_NAMES_B = tuple(name.encode("ascii") for name in NIL_FROM_APPKIT)
ALLOW = re.compile(r"//\s*crash-allow:\s*\S")


def hits_in_source(text: str, rel: str) -> list[str]:
    # Blanking comments and strings cannot introduce a method name.
    if not any(name in text for name in NIL_FROM_APPKIT):
        return []
    code = traps.strip_comments_and_strings(text)
    lines = text.split("\n")
    hits = []
    for match in OVERRIDE.finditer(code):
        name, kind, optional = match.groups()
        if kind.rsplit(".", 1)[-1] != NIL_FROM_APPKIT[name] or optional:
            continue
        line = code.count("\n", 0, match.start())
        if ALLOW.search(lines[line]) or (line > 0 and ALLOW.search(lines[line - 1])):
            continue
        hits.append(f"{rel}:{line + 1}: override {name}(_: {kind}) takes a nonnull {kind}, but macOS sends nil "
                    f"(macOS 14.0 ended cmux NEXT at launch): declare it {kind}? and return on nil")
    return hits


def check_root(root: Path, files: list[str], changed_range: str = "") -> list[str]:
    if files:
        listed = traps.swift_files(root, files)
    elif changed_range:
        changed = traps.changed_files_in_range(root, changed_range)
        if not changed:
            return []
        listed = [(root / rel, rel) for rel in sorted(changed) if (root / rel).is_file()]
    else:
        grepped = traps._git_grep_swift_files(root, tuple(NIL_FROM_APPKIT), word=False)
        listed = grepped if grepped is not None else traps.swift_files(root, [])
    findings = []
    for path, rel in listed:
        try:
            with open(path, "rb") as handle:
                raw_b = handle.read()
        except OSError:
            continue
        if not any(name_b in raw_b for name_b in _NIL_NAMES_B):
            continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        findings += hits_in_source(text, rel)
    return findings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=traps.ROOT, help="Repository root (default: repo containing this script)")
    parser.add_argument("--changed-range", default="", help="Only check changed Swift files in BASE..TIP")
    parser.add_argument("files", nargs="*", help="Optional Swift files to check instead of scanning the packages")
    args = parser.parse_args(argv)
    findings = check_root(args.root, args.files, changed_range=args.changed_range)
    for finding in findings:
        print("appkit-nil-argument: " + finding)
    if findings:
        print(f"check-appkit-nil-arguments: {len(findings)} violation(s).")
        return 1
    print("check-appkit-nil-arguments: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
