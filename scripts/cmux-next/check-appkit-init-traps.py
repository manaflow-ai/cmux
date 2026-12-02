#!/usr/bin/env python3
"""Fail on Swift AppKit subclasses that trigger `_swift_stdlib_reportUnimplementedInitializer` (SIGTRAP).

# guard-inputs: Packages/macOS/**/*.swift

In Objective-C, AppKit's convenience initializers dispatch back to `self`'s designated initializer:
  - `NSTextView.init(frame:)` / `init()` / `init(usingTextLayoutManager:)` -> `[self initWithFrame:textContainer:]`
  - `NSView` (and subclasses) `init()` -> `[self initWithFrame:NSZeroRect]`
  - `NSCell` (and subclasses) `init()` -> `[self initTextCell:@""]`
  - `NSViewController.init()` -> `[self initWithNibName:nil bundle:nil]`
  - `NSWindowController.init()` -> `[self initWithWindow:nil]`

When a Swift subclass defines a custom designated `init(...)`, Swift stops inheriting the superclass's
designated initializers and synthesizes a trap stub (`_swift_stdlib_reportUnimplementedInitializer` ->
`brk #1`, SIGTRAP) for each unimplemented one. Calling the superclass's convenience/forwarding
initializer via `super.init(...)` without overriding that designated initializer compiles cleanly and
aborts the app at runtime.

This crashed Nightly `1.0.0-nightly.4675756871301` on every right-click (manaflow-ai/cmux#71504, fixed
in #72356): `MenuFieldEditor: NSTextView` defined `public init() { super.init(frame: .zero) }` without
overriding `init(frame:textContainer:)`.

Fix: either use `convenience init()` calling `self.init(...)` (inheriting all designated initializers,
as `OmnibarFieldEditor` and `MenuFieldEditor` do) or override the superclass's designated initializer.

Usage:
  python3 -I scripts/cmux-next/check-appkit-init-traps.py [--root REPO] [FILE ...]
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SKIP_DIRS = {".build", ".swiftpm", "DerivedData", "node_modules", ".git"}


@dataclass(frozen=True)
class Rule:
    superclasses: frozenset[str]
    bad_super_init: re.Pattern[str]
    required_override: re.Pattern[str]
    designated_name: str
    fix_hint: str


NSVIEW_CLASSES = frozenset({
    "NSView",
    "NSControl",
    "NSTextField",
    "NSSearchField",
    "NSSecureTextField",
    "NSButton",
    "NSPopUpButton",
    "NSTableView",
    "NSOutlineView",
    "NSScrollView",
    "NSClipView",
    "NSSplitView",
    "NSStackView",
    "NSBox",
    "NSCollectionView",
    "NSImageView",
    "NSSegmentedControl",
    "NSSlider",
    "NSSwitch",
    "NSComboBox",
    "NSDatePicker",
    "NSProgressIndicator",
    "NSVisualEffectView",
    "NSGlassEffectView",
})

NSCELL_CLASSES = frozenset({
    "NSCell",
    "NSActionCell",
    "NSTextFieldCell",
    "NSSearchFieldCell",
    "NSButtonCell",
    "NSPopUpButtonCell",
})

RULES: tuple[Rule, ...] = (
    Rule(
        superclasses=frozenset({"NSTextView"}),
        # super.init(), super.init(frame: <expr>) without textContainer:, or super.init(usingTextLayoutManager: ...)
        bad_super_init=re.compile(
            r"\bsuper\s*\.\s*init\s*\(\s*(?:\)|frame\s*:(?![^)]*\btextContainer\s*:)|usingTextLayoutManager\s*:)"
        ),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*frame\b[^)]*\btextContainer\b"),
        designated_name="init(frame:textContainer:)",
        fix_hint="use `convenience init()` calling `self.init(frame: .zero)` or override `init(frame:textContainer:)`",
    ),
    Rule(
        superclasses=NSVIEW_CLASSES,
        bad_super_init=re.compile(r"\bsuper\s*\.\s*init\s*\(\s*\)"),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*frame\b"),
        designated_name="init(frame:)",
        fix_hint="call `super.init(frame: .zero)`, use `convenience init()`, or override `init(frame:)`",
    ),
    Rule(
        superclasses=NSCELL_CLASSES,
        bad_super_init=re.compile(r"\bsuper\s*\.\s*init\s*\(\s*\)"),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*textCell\b"),
        designated_name="init(textCell:)",
        fix_hint="call `super.init(textCell: \"\")`, use `convenience init()`, or override `init(textCell:)`",
    ),
    Rule(
        superclasses=frozenset({"NSViewController"}),
        bad_super_init=re.compile(r"\bsuper\s*\.\s*init\s*\(\s*\)"),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*nibName\b[^)]*\bbundle\b"),
        designated_name="init(nibName:bundle:)",
        fix_hint="call `super.init(nibName: nil, bundle: nil)`, use `convenience init()`, or override `init(nibName:bundle:)`",
    ),
    Rule(
        superclasses=frozenset({"NSWindowController"}),
        bad_super_init=re.compile(r"\bsuper\s*\.\s*init\s*\(\s*\)"),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*window\b"),
        designated_name="init(window:)",
        fix_hint="call `super.init(window: nil)`, use `convenience init()`, or override `init(window:)`",
    ),
)

ALL_SUPERCLASSES = frozenset().union(*(rule.superclasses for rule in RULES))
ANY_SUPERCLASS = re.compile(r"\b(?:" + "|".join(sorted(ALL_SUPERCLASSES)) + r")\b")

CLASS_DECL = re.compile(
    r"\bclass\s+(?P<name>[A-Za-z_]\w*)(?:<[^>]*>)?\s*:\s*(?P<bases>[^{;]+)\{"
)
NESTED_TYPE = re.compile(
    r"\b(?:class|struct|enum|actor)\s+[A-Za-z_]\w*[^{;]*\{"
)
INIT_DECL = re.compile(
    r"(?P<mods>(?:@[\w.]+(?:\([^)]*\))?\s+|(?:public|package|internal|private|fileprivate|open|final|override|required|convenience|nonisolated)\s+)*)"
    r"\binit(?:\?|!)?\s*\("
)


def strip_comments_and_strings(text: str) -> str:
    """Blank comments and string literals, keeping offsets and newlines intact."""
    out = list(text)
    i, n = 0, len(text)

    def blank(a: int, b: int) -> None:
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth += 1
                    j += 2
                elif text.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            blank(i, j)
            i = j
        elif text[i] == '"' or (text[i] == "#" and re.match(r'#+"', text[i:])):
            m = re.match(r'(#*)("""|")', text[i:])
            if not m:
                i += 1
                continue
            hashes, quotes = m.group(1), m.group(2)
            close = quotes + hashes
            j = i + len(m.group(0))
            while j < n:
                if text[j] == "\\" and not hashes:
                    j += 2
                    continue
                if text.startswith(close, j):
                    j += len(close)
                    break
                j += 1
            blank(i, j)
            i = j
        else:
            i += 1
    return "".join(out)


def find_matching(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    for i in range(open_idx, len(text)):
        c = text[i]
        if c == open_ch:
            depth += 1
        elif c == close_ch:
            depth -= 1
            if depth == 0:
                return i
    return -1


def blank_nested_types(body: str) -> str:
    """Replace nested class/struct/enum/actor bodies with spaces (preserving newlines) so they don't bleed."""
    out = list(body)
    pos = 0
    while True:
        m = NESTED_TYPE.search(body, pos)
        if not m:
            break
        open_brace = m.end() - 1
        close_brace = find_matching(body, open_brace, "{", "}")
        if close_brace < 0:
            break
        for k in range(m.start(), close_brace + 1):
            if out[k] != "\n":
                out[k] = " "
        pos = close_brace + 1
    return "".join(out)


def first_superclass(bases: str) -> str | None:
    """The first inheritance clause item (with module prefix stripped), if any."""
    # Ignore any `where ...` clause at the end of the inheritance list.
    clause = re.split(r"\bwhere\b", bases, maxsplit=1)[0]
    first = clause.split(",", 1)[0].strip()
    if not first:
        return None
    # Strip generic arguments and module qualifier (e.g. `AppKit.NSTextView` -> `NSTextView`).
    first = first.split("<", 1)[0].strip()
    return first.rsplit(".", 1)[-1].strip()


def hits_in_source(text: str, rel: str) -> list[str]:
    if "super" not in text or "class" not in text or not ANY_SUPERCLASS.search(text):
        return []
    code = strip_comments_and_strings(text)
    findings: list[str] = []
    for match in CLASS_DECL.finditer(code):
        cls = match.group("name")
        sup = first_superclass(match.group("bases"))
        if not sup:
            continue
        matching_rules = [rule for rule in RULES if sup in rule.superclasses]
        if not matching_rules:
            continue
        open_brace = match.end() - 1
        close_brace = find_matching(code, open_brace, "{", "}")
        if close_brace < 0:
            continue
        body_start = open_brace + 1
        own_body = blank_nested_types(code[body_start:close_brace])
        for rule in matching_rules:
            if rule.required_override.search(own_body):
                continue
            # Scan every non-convenience init in this class's own body.
            for init_match in INIT_DECL.finditer(own_body):
                mods = init_match.group("mods") or ""
                if re.search(r"\bconvenience\b", mods):
                    continue
                paren_open = init_match.end() - 1
                paren_close = find_matching(own_body, paren_open, "(", ")")
                if paren_close < 0:
                    continue
                brace_open = own_body.find("{", paren_close + 1)
                if brace_open < 0:
                    continue
                # Ensure nothing unexpected like another declaration precedes the brace.
                between = own_body[paren_close + 1 : brace_open]
                if ";" in between or "}" in between:
                    continue
                brace_close = find_matching(own_body, brace_open, "{", "}")
                if brace_close < 0:
                    continue
                init_body = own_body[brace_open + 1 : brace_close]
                bad = rule.bad_super_init.search(init_body)
                if bad:
                    abs_offset = body_start + brace_open + 1 + bad.start()
                    line = code.count("\n", 0, abs_offset) + 1
                    findings.append(
                        f"{rel}:{line}: `{cls}: {sup}` calls forwarding `super.init` without overriding "
                        f"`{rule.designated_name}` (SIGTRAP via _swift_stdlib_reportUnimplementedInitializer); "
                        f"{rule.fix_hint}"
                    )
    return findings


def swift_files(root: Path, explicit: list[str]) -> list[tuple[Path, str]]:
    if explicit:
        out = []
        for item in explicit:
            p = Path(item)
            abs_path = p if p.is_absolute() else (root / p)
            if abs_path.is_file() and abs_path.suffix == ".swift":
                try:
                    rel = abs_path.resolve().relative_to(root.resolve()).as_posix()
                except ValueError:
                    rel = abs_path.as_posix()
                out.append((abs_path, rel))
        return sorted(out, key=lambda pair: pair[1])

    macos_dir = root / "Packages" / "macOS"
    if not macos_dir.is_dir():
        return []
    out = []
    for dirpath, dirnames, filenames in os.walk(macos_dir):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            if not name.endswith(".swift"):
                continue
            abs_path = Path(dirpath) / name
            rel = abs_path.relative_to(root).as_posix()
            out.append((abs_path, rel))
    return out


def check_root(root: Path, explicit: list[str] | None = None) -> list[str]:
    findings: list[str] = []
    for path, rel in swift_files(root, explicit or []):
        text = path.read_text(encoding="utf-8", errors="replace")
        findings.extend(hits_in_source(text, rel))
    return findings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root (default: repo containing this script)")
    parser.add_argument("files", nargs="*", help="Optional Swift files to check instead of scanning Packages/macOS")
    args = parser.parse_args(argv)
    findings = check_root(args.root, args.files)
    for finding in findings:
        print("appkit-init-trap: " + finding)
    if findings:
        print(f"check-appkit-init-traps: {len(findings)} violation(s).")
        return 1
    print("check-appkit-init-traps: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
