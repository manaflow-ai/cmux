#!/usr/bin/env python3
"""Fail on Swift AppKit subclasses that trigger `_swift_stdlib_reportUnimplementedInitializer` (SIGTRAP).

# guard-inputs: Packages/macOS/**/*.swift Packages/Shared/**/*.swift Packages/iOS/**/*.swift

In Objective-C, AppKit's convenience initializers dispatch back to `self`'s designated initializer:
  - `NSTextView.init(frame:)` / `init()` / `init(usingTextLayoutManager:)` -> `[self initWithFrame:textContainer:]`
  - `NSView` (and subclasses) `init()` -> `[self initWithFrame:NSZeroRect]`
  - `NSCell` (and subclasses) `init()` -> `[self initTextCell:@""]`
  - `NSViewController.init()` -> `[self initWithNibName:nil bundle:nil]`
  - `NSWindowController.init()` -> `[self initWithWindow:nil]`

AppKit's copies do the same: `-[NSMenuItem copyWithZone:]` (and `-[NSMenu copyWithZone:]` for each of its items)
sends `-init` to the item's own class, which forwards to `initWithTitle:action:keyEquivalent:`; NSMenu's copy reaches
`initWithTitle:`, NSToolbarItem's (the customization palette) `initWithItemIdentifier:`, NSShadow's and NSBezierPath's
`init`. So for those classes any custom designated init is enough to trap, whatever `super.init` it calls
(manaflow-ai/cmux#72444 class sweep).

When a Swift subclass defines a custom designated `init(...)`, Swift stops inheriting the superclass's
designated initializers and synthesizes a trap stub (`_swift_stdlib_reportUnimplementedInitializer` ->
`brk #1`, SIGTRAP) for each unimplemented one. Calling the superclass's convenience/forwarding
initializer via `super.init(...)` without overriding that designated initializer compiles cleanly and
aborts the app at runtime.

This crashed Nightly `1.0.0-nightly.4675756871301` on every right-click (manaflow-ai/cmux#71504, fixed
in #72356): `MenuFieldEditor: NSTextView` defined `public init() { super.init(frame: .zero) }` without
overriding `init(frame:textContainer:)`.

Fix: either use `convenience init()` calling `self.init(...)` (inheriting all designated initializers,
as `OmnibarFieldEditor` does) or override the superclass's designated initializer(s).

Fix for a copy path: make the custom init `convenience` (stored properties take defaults; override
`copy(with:)` to carry them), or override the designated initializer the copy reaches.

Scans tracked Swift under Packages/macOS, Packages/Shared (MessagesLab ships in cmux-next) and Packages/iOS
(its Mac UI targets).

Usage:
  python3 -I scripts/cmux-next/check-appkit-init-traps.py [--root REPO] [--changed-range BASE..TIP] [FILE ...]
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
import re
import subprocess
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCAN_ROOTS = ("Packages/macOS", "Packages/Shared", "Packages/iOS")
SKIP_DIRS = {".build", ".swiftpm", "DerivedData", "node_modules", ".git"}


@dataclass(frozen=True)
class Rule:
    superclasses: frozenset[str]
    bad_label_sets: frozenset[tuple[str, ...]]
    required_override: re.Pattern[str]
    designated_name: str
    fix_hint: str


# Complete standard AppKit / Apple-framework NSView subclasses whose designated initializer is `init(frame:)`
# (so `super.init()` forwards through `-[NSView init]` -> `[self initWithFrame:NSZeroRect]`).
NSVIEW_CLASSES = frozenset({
    "NSView",
    "NSControl",
    "NSText",
    "NSTextField",
    "NSSearchField",
    "NSSecureTextField",
    "NSTokenField",
    "NSComboBox",
    "NSComboButton",
    "NSButton",
    "NSPopUpButton",
    "NSStatusBarButton",
    "NSColorWell",
    "NSDatePicker",
    "NSLevelIndicator",
    "NSPathControl",
    "NSRuleEditor",
    "NSPredicateEditor",
    "NSSegmentedControl",
    "NSSlider",
    "NSStepper",
    "NSSwitch",
    "NSBrowser",
    "NSMatrix",
    "NSForm",
    "NSTableView",
    "NSOutlineView",
    "NSTableCellView",
    "NSTableRowView",
    "NSTableHeaderView",
    "NSScrollView",
    "NSClipView",
    "NSSplitView",
    "NSStackView",
    "NSGridView",
    "NSBox",
    "NSTabView",
    "NSCollectionView",
    "NSImageView",
    "NSProgressIndicator",
    "NSRulerView",
    "NSOpenGLView",
    "NSVisualEffectView",
    "NSGlassEffectView",
    "NSGlassEffectContainerView",
    "NSScrubber",
    "NSScrubberArrangedView",
    "NSScrubberItemView",
    "NSScrubberTextItemView",
    "NSScrubberImageItemView",
    "NSScrubberSelectionView",
    "WKWebView",
    "MTKView",
    "PDFView",
    "AVPlayerView",
    "QLPreviewView",
    "SCNView",
    "SKView",
    "MKMapView",
})

# Standard AppKit NSCell subclasses whose designated initializer is `init(textCell:)`
# (so `super.init()` forwards through `-[NSCell init]` -> `[self initTextCell:@""]`).
NSCELL_CLASSES = frozenset({
    "NSCell",
    "NSActionCell",
    "NSTextFieldCell",
    "NSSearchFieldCell",
    "NSSecureTextFieldCell",
    "NSTokenFieldCell",
    "NSComboBoxCell",
    "NSButtonCell",
    "NSPopUpButtonCell",
    "NSMenuItemCell",
    "NSDatePickerCell",
    "NSLevelIndicatorCell",
    "NSPathCell",
    "NSSegmentedCell",
    "NSSliderCell",
    "NSStepperCell",
    "NSImageCell",
    "NSFormCell",
    "NSBrowserCell",
    "NSTableHeaderCell",
})

NSVIEW_CONTROLLER_CLASSES = frozenset({
    "NSViewController",
    "NSPageController",
    "NSSplitViewController",
    "NSTabViewController",
    "NSTitlebarAccessoryViewController",
    "NSCollectionViewItem",
})

RULES: tuple[Rule, ...] = (
    Rule(
        superclasses=frozenset({"NSTextView"}),
        bad_label_sets=frozenset({(), ("frame",), ("usingTextLayoutManager",)}),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*frame\b[^)]*\btextContainer\b"),
        designated_name="init(frame:textContainer:)",
        fix_hint="use `convenience init()` calling `self.init(frame: .zero)` or override `init(frame:textContainer:)`",
    ),
    Rule(
        superclasses=NSVIEW_CLASSES,
        bad_label_sets=frozenset({()}),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*frame\b"),
        designated_name="init(frame:)",
        fix_hint="call `super.init(frame: .zero)`, use `convenience init()`, or override `init(frame:)`",
    ),
    Rule(
        superclasses=NSCELL_CLASSES,
        bad_label_sets=frozenset({()}),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*textCell\b"),
        designated_name="init(textCell:)",
        fix_hint="call `super.init(textCell: \"\")`, use `convenience init()`, or override `init(textCell:)`",
    ),
    Rule(
        superclasses=NSVIEW_CONTROLLER_CLASSES,
        bad_label_sets=frozenset({()}),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*nibName\b[^)]*\bbundle\b"),
        designated_name="init(nibName:bundle:)",
        fix_hint="call `super.init(nibName: nil, bundle: nil)`, use `convenience init()`, or override `init(nibName:bundle:)`",
    ),
    Rule(
        superclasses=frozenset({"NSWindowController"}),
        bad_label_sets=frozenset({()}),
        required_override=re.compile(r"\boverride\s+init\s*\(\s*window\b"),
        designated_name="init(window:)",
        fix_hint="call `super.init(window: nil)`, use `convenience init()`, or override `init(window:)`",
    ),
)

_OVERRIDE = r"\boverride\s+(?:(?:public|open|package|internal|nonisolated|@MainActor)\s+)*init\s*\(\s*"


@dataclass(frozen=True)
class CopyRule:
    designated_name: str
    required_override: re.Pattern[str]
    path: str


# AppKit classes whose copy sends -init to `[self class]`, which forwards to this designated initializer
# (each probed on macOS 27: a subclass with its own designated init aborts in copy()).
COPY_RULES: dict[str, CopyRule] = {
    "NSMenuItem": CopyRule(
        "init(title:action:keyEquivalent:)",
        re.compile(_OVERRIDE + r"title\b[^)]*\baction\b[^)]*\bkeyEquivalent\b"),
        "-[NSMenuItem copyWithZone:] / -[NSMenu copyWithZone:] -> -init",
    ),
    "NSMenu": CopyRule(
        "init(title:)",
        re.compile(_OVERRIDE + r"title\b[^,)]*\)"),
        "-[NSMenu copyWithZone:] -> -init",
    ),
    "NSToolbarItem": CopyRule(
        "init(itemIdentifier:)",
        re.compile(_OVERRIDE + r"itemIdentifier\b"),
        "-[NSToolbarItem copyWithZone:] (customization palette)",
    ),
    "NSShadow": CopyRule("init()", re.compile(_OVERRIDE + r"\)"), "-[NSShadow copyWithZone:] -> -init"),
    "NSBezierPath": CopyRule("init()", re.compile(_OVERRIDE + r"\)"), "-[NSBezierPath copyWithZone:] -> -init"),
}

ALL_SUPERCLASSES = frozenset().union(*(rule.superclasses for rule in RULES), COPY_RULES)
SUPERCLASS_TO_RULE: dict[str, Rule] = {
    sup: rule for rule in RULES for sup in rule.superclasses
}

CLASS_DECL = re.compile(
    r"\bclass\s+(?P<name>[A-Za-z_]\w*)(?:<[^>]*>)?\s*:\s*(?P<bases>[^{;]+)\{"
)
NESTED_TYPE = re.compile(
    r"\b(?:class|struct|enum|actor)\s+[A-Za-z_]\w*[^{;]*\{"
)
INIT_DECL = re.compile(
    r"(?<![.\w])(?P<mods>(?:@[\w.]+(?:\([^)]*\))?\s+|(?:public|package|internal|private|fileprivate|open|final|override|required|convenience|nonisolated)\s+)*)"
    r"\binit(?:\?|!)?\s*\("
)
_INIT_HEAD = re.compile(r"init(?:\?|!)?\s*\(")
_CONVENIENCE_RE = re.compile(r"\bconvenience\b")
INIT_POST_PAREN = re.compile(r"^\s*(?:(?:async|throws(?:\s*\([^)]*\))?|rethrows)\s*)*(?:where\b[^{;]*)?$")
SUPER_INIT = re.compile(r"\bsuper\s*\.\s*init\s*\(")
ARG_LABEL = re.compile(r"^\s*([A-Za-z_]\w*)\s*:")


@dataclass(frozen=True)
class ClassInfo:
    name: str
    superclass: str
    designated_inits: frozenset[tuple[str, ...]]


_STRIP_TOK = re.compile(r'//|/\*|(#*)("""|")')
_BLOCK_COMMENT_TOK = re.compile(r"/\*|\*/")
_PLAIN_CLOSE = re.compile(r'["\\]')
_MULTI_CLOSE = re.compile(r'"""|\\')
_NON_NL = re.compile(r"[^\n]+")
_MATCH_PATTERNS = {
    ("{", "}"): re.compile(r"[{}]"),
    ("(", ")"): re.compile(r"[()]"),
}


_FAST_STRIP_RE = re.compile(r'//[^\n]*|"[^"\\]*(?:\\[\s\S][^"\\]*)*(?:"|\\?\Z)')


def _blank_span(chunk: str) -> str:
    if "\n" not in chunk:
        return " " * len(chunk)
    return _NON_NL.sub(lambda m: " " * len(m.group(0)), chunk)


def _blank_match(match: re.Match[str]) -> str:
    s = match.group(0)
    if "\n" not in s:
        return " " * len(s)
    return _NON_NL.sub(lambda m: " " * len(m.group(0)), s)


def strip_comments_and_strings(text: str) -> str:
    """Blank comments and string literals, keeping offsets and newlines intact."""
    if "//" not in text and "/*" not in text and '"' not in text:
        return text
    if "/*" not in text and '#"' not in text and '"""' not in text:
        return _FAST_STRIP_RE.sub(_blank_match, text)
    out: list[str] = []
    last = 0
    i, n = 0, len(text)
    while i < n:
        match = _STRIP_TOK.search(text, i)
        if match is None:
            break
        pos = match.start()
        tok = match.group(0)
        if pos > last:
            out.append(text[last:pos])
        if tok == "//":
            j = text.find("\n", pos + 2)
            j = n if j < 0 else j
            out.append(" " * (j - pos))
            last = i = j
        elif tok == "/*":
            depth, j = 1, pos + 2
            while depth:
                bm = _BLOCK_COMMENT_TOK.search(text, j)
                if bm is None:
                    j = n
                    break
                depth += 1 if bm.group(0) == "/*" else -1
                j = bm.end()
            out.append(_blank_span(text[pos:j]))
            last = i = j
        else:
            hashes, quotes = match.group(1), match.group(2)
            close = quotes + hashes
            j = match.end()
            if hashes:
                end = text.find(close, j)
                j = n if end < 0 else end + len(close)
            else:
                closer = _MULTI_CLOSE if quotes == '"""' else _PLAIN_CLOSE
                while j < n:
                    cm = closer.search(text, j)
                    if cm is None:
                        j = n
                        break
                    if cm.group(0) == "\\":
                        j = cm.end() + 1
                    else:
                        j = cm.end()
                        break
            out.append(_blank_span(text[pos:j]))
            last = i = j
    if last == 0:
        return text
    if last < n:
        out.append(text[last:])
    return "".join(out)


def find_matching(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    pat = _MATCH_PATTERNS.get((open_ch, close_ch))
    if pat is not None:
        depth = 0
        for m in pat.finditer(text, open_idx):
            if m.group(0) == open_ch:
                depth += 1
            else:
                depth -= 1
                if depth == 0:
                    return m.start()
        return -1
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
    if "class" not in body and "struct" not in body and "enum" not in body and "actor" not in body:
        return body
    m = NESTED_TYPE.search(body)
    if not m:
        return body
    parts: list[str] = []
    pos = 0
    while m is not None:
        open_brace = m.end() - 1
        close_brace = find_matching(body, open_brace, "{", "}")
        if close_brace < 0:
            break
        if m.start() > pos:
            parts.append(body[pos:m.start()])
        parts.append(_blank_span(body[m.start():close_brace + 1]))
        pos = close_brace + 1
        m = NESTED_TYPE.search(body, pos)
    if not parts:
        return body
    if pos < len(body):
        parts.append(body[pos:])
    return "".join(parts)


def first_superclass(bases: str) -> str | None:
    """The first inheritance clause item (with module prefix stripped), if any."""
    clause = re.split(r"\bwhere\b", bases, maxsplit=1)[0]
    first = clause.split(",", 1)[0].strip()
    if not first:
        return None
    first = first.split("<", 1)[0].strip()
    return first.rsplit(".", 1)[-1].strip()


def split_top_level(text: str) -> list[str]:
    """Split comma-separated arguments/parameters at nesting depth 0 for (), [], {}."""
    if not text.strip():
        return []
    parts: list[str] = []
    start = 0
    depth = 0
    for i, ch in enumerate(text):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            parts.append(text[start:i])
            start = i + 1
    parts.append(text[start:])
    return parts


def call_argument_labels(arg_text: str) -> tuple[str, ...]:
    """Top-level argument labels for a Swift call argument list ('' for unlabeled args)."""
    labels: list[str] = []
    for part in split_top_level(arg_text):
        m = ARG_LABEL.match(part)
        labels.append(m.group(1) if m else "")
    return tuple(labels)


def init_param_labels(param_text: str) -> tuple[str, ...]:
    """External parameter labels for a Swift `init(...)` parameter list."""
    labels: list[str] = []
    for part in split_top_level(param_text):
        before_colon = part.split(":", 1)[0].strip()
        # Strip leading attributes like `@escaping` or `@MainActor`.
        before_colon = re.sub(r"(?:@[\w.]+(?:\([^)]*\))?\s+)+", "", before_colon).strip()
        if not before_colon:
            continue
        first_word = before_colon.split()[0]
        labels.append("" if first_word == "_" else first_word)
    return tuple(labels)


def iter_designated_inits(own_body: str) -> list[tuple[str, int, str]]:
    """Yield `(param_text, body_start_offset, init_body)` for each designated `init` declared at member depth 0.

    Skipping nested `{ ... }` blocks and rejecting `.init(` ensures calls like `self.init(...)` or
    `super.init(...)` inside method/initializer bodies are never mistaken for `init` declarations.
    """
    if "init" not in own_body:
        return []
    results: list[tuple[str, int, str]] = []
    i, n = 0, len(own_body)
    while i < n:
        km = _INIT_HEAD.search(own_body, i)
        if not km:
            break
        ks = km.start()
        next_brace = own_body.find("{", i, ks)
        if next_brace != -1:
            close = find_matching(own_body, next_brace, "{", "}")
            i = n if close < 0 else close + 1
            continue
        if ks > 0 and (own_body[ks - 1].isalnum() or own_body[ks - 1] in "._"):
            i = ks + 4
            continue
        paren_open = km.end() - 1
        paren_close = find_matching(own_body, paren_open, "(", ")")
        if paren_close < 0:
            i = km.end()
            continue
        brace_open = own_body.find("{", paren_close + 1)
        if brace_open < 0:
            i = paren_close + 1
            continue
        between = own_body[paren_close + 1 : brace_open]
        if not INIT_POST_PAREN.match(between):
            i = paren_close + 1
            continue
        brace_close = find_matching(own_body, brace_open, "{", "}")
        if brace_close < 0:
            break
        is_convenience = False
        if "convenience" in own_body[i:ks]:
            m = INIT_DECL.search(own_body, i, km.end())
            if m and m.end() == km.end():
                is_convenience = bool(_CONVENIENCE_RE.search(m.group("mods") or ""))
        if not is_convenience:
            param_text = own_body[paren_open + 1 : paren_close]
            init_body = own_body[brace_open + 1 : brace_close]
            results.append((param_text, brace_open + 1, init_body))
        i = brace_close + 1
    return results


def extract_class_infos(text: str, *, code: str | None = None) -> list[ClassInfo]:
    """Extract lightweight (name, superclass, designated_init_labels) records for transitive resolution."""
    if "class" not in text or ":" not in text:
        return []
    if code is None:
        code = strip_comments_and_strings(text)
    infos: list[ClassInfo] = []
    for match in CLASS_DECL.finditer(code):
        sup = first_superclass(match.group("bases"))
        if not sup:
            continue
        open_brace = match.end() - 1
        close_brace = find_matching(code, open_brace, "{", "}")
        if close_brace < 0:
            continue
        own_body = blank_nested_types(code[open_brace + 1 : close_brace])
        desig = frozenset(init_param_labels(param_text) for param_text, _, _ in iter_designated_inits(own_body))
        infos.append(ClassInfo(name=match.group("name"), superclass=sup, designated_inits=desig))
    return infos


def resolve_rule(
    sup: str,
    class_map: dict[str, list[ClassInfo]],
    call_labels: tuple[str, ...],
) -> tuple[Rule, str] | None:
    """Resolve `sup` (directly or transitively through project Swift classes) to an AppKit Rule.

    Stops walking if an intermediate Swift superclass defines a designated initializer matching
    `call_labels`, because `super.init(...)` then targets that Swift initializer rather than
    AppKit's forwarding convenience initializer.
    """
    cur = sup
    seen: set[str] = set()
    while cur and cur not in seen:
        seen.add(cur)
        direct = SUPERCLASS_TO_RULE.get(cur)
        if direct is not None:
            return (direct, cur) if call_labels in direct.bad_label_sets else None
        candidates = class_map.get(cur)
        if not candidates or len(candidates) != 1:
            return None
        info = candidates[0]
        if call_labels in info.designated_inits:
            return None
        cur = info.superclass
    return None


def resolve_copy_rule(sup: str, class_map: dict[str, list[ClassInfo]]) -> tuple[CopyRule, str] | None:
    """The copy rule of `sup`'s AppKit base, walking project Swift superclasses. Trap stubs are per class, so an
    intermediate class that overrides the designated init does not cover a subclass with its own init."""
    cur = sup
    seen: set[str] = set()
    while cur and cur not in seen:
        seen.add(cur)
        rule = COPY_RULES.get(cur)
        if rule is not None:
            return rule, cur
        if cur in SUPERCLASS_TO_RULE:
            return None
        candidates = class_map.get(cur)
        if not candidates or len(candidates) != 1:
            return None
        cur = candidates[0].superclass
    return None


def own_designated_inits(own_body: str) -> list[tuple[str, ...]]:
    """Parameter labels of the non-convenience initializers declared in a class body. `init(coder:)` counts: any
    designated init, that one too, stops Swift inheriting the superclass's designated initializers."""
    return [init_param_labels(param_text) for param_text, _start, _body in iter_designated_inits(own_body)]


def hits_in_source(
    text: str,
    rel: str,
    class_map: dict[str, list[ClassInfo]] | None = None,
    *,
    code: str | None = None,
) -> list[str]:
    if "super" not in text or "class" not in text or ":" not in text:
        return []
    if code is None:
        code = strip_comments_and_strings(text)
    local_map: dict[str, list[ClassInfo]] = {}
    if class_map is None:
        for info in extract_class_infos(text, code=code):
            local_map.setdefault(info.name, []).append(info)
        lookup = local_map
    else:
        lookup = class_map

    findings: list[str] = []
    for match in CLASS_DECL.finditer(code):
        cls = match.group("name")
        sup = first_superclass(match.group("bases"))
        if not sup:
            continue
        open_brace = match.end() - 1
        close_brace = find_matching(code, open_brace, "{", "}")
        if close_brace < 0:
            continue
        body_start = open_brace + 1
        own_body = blank_nested_types(code[body_start:close_brace])
        copy_resolved = resolve_copy_rule(sup, lookup)
        if copy_resolved is not None and own_designated_inits(own_body):
            copy_rule, appkit_base = copy_resolved
            if not copy_rule.required_override.search(own_body):
                line = code.count("\n", 0, match.start()) + 1
                lineage = sup if sup == appkit_base else f"{sup} -> {appkit_base}"
                findings.append(
                    f"{rel}:{line}: `{cls}: {lineage}` declares its own designated init, so AppKit's copy "
                    f"({copy_rule.path}) reaches the unimplemented `{copy_rule.designated_name}` (SIGTRAP via "
                    f"_swift_stdlib_reportUnimplementedInitializer); make the init `convenience` (properties take "
                    f"defaults, `copy(with:)` carries them) or override `{copy_rule.designated_name}`"
                )
        if "super" not in own_body:
            continue
        for _param_text, init_body_start, init_body in iter_designated_inits(own_body):
            for super_match in SUPER_INIT.finditer(init_body):
                call_open = super_match.end() - 1
                call_close = find_matching(init_body, call_open, "(", ")")
                if call_close < 0:
                    continue
                labels = call_argument_labels(init_body[call_open + 1 : call_close])
                resolved = resolve_rule(sup, lookup, labels)
                if resolved is None:
                    continue
                rule, appkit_base = resolved
                if rule.required_override.search(own_body):
                    continue
                abs_offset = body_start + init_body_start + super_match.start()
                line = code.count("\n", 0, abs_offset) + 1
                lineage = sup if sup == appkit_base else f"{sup} -> {appkit_base}"
                findings.append(
                    f"{rel}:{line}: `{cls}: {lineage}` calls forwarding `super.init` without overriding "
                    f"`{rule.designated_name}` (SIGTRAP via _swift_stdlib_reportUnimplementedInitializer); "
                    f"{rule.fix_hint}"
                )
    return findings


def _abort_proc(proc: subprocess.Popen[bytes] | None) -> None:
    if proc is None:
        return
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait()
    except OSError:
        pass
    for pipe in (proc.stdout, proc.stderr):
        if pipe is not None:
            try:
                pipe.close()
            except OSError:
                pass


def tracked_macos_swift_files(root: Path) -> list[tuple[Path, str]] | None:
    """Return tracked Swift files under SCAN_ROOTS when `root` is a git checkout, else None."""
    if not (root / ".git").exists():
        return None
    try:
        out = subprocess.run(
            ["git", "-c", "core.quotePath=false", "-C", str(root), "ls-files", "-z", "--", *SCAN_ROOTS],
            check=True,
            capture_output=True,
        ).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError):
        return None
    root_str = str(root)
    join = os.path.join
    isfile = os.path.isfile
    files: list[tuple[Path, str]] = []
    for rel in sorted(p for p in out.split("\0") if p.endswith(".swift")):
        full = join(root_str, rel)
        if isfile(full):
            files.append((Path(full), rel))
    return files


def _git_grep_swift_files(
    root: Path,
    needles: tuple[str, ...],
    *,
    word: bool = False,
) -> list[tuple[Path, str]] | None:
    """Return tracked Swift files under SCAN_ROOTS matching any of NEEDLES (plus any tracked symlinks).
    Returns None when `root` is not a git checkout or git grep fails."""
    if not (root / ".git").exists():
        return None
    existing = [r for r in SCAN_ROOTS if (root / r).is_dir()]
    if not existing:
        return []
    pathspecs = [f"{r}/**/*.swift" for r in existing]
    grep_cmd = [
        "git", "--glob-pathspecs", "-c", "core.quotePath=false", "-c", "grep.ignoreCase=false",
        "-c", "grep.fullName=false", "-C", str(root), "grep",
        "--no-color", "--no-recurse-submodules", "-alwFz" if word else "-alFz",
    ]
    for needle in needles:
        grep_cmd.extend(["-e", needle])
    grep_cmd.append("--")
    grep_cmd.extend(pathspecs)
    ls_cmd = ["git", "--glob-pathspecs", "-c", "core.quotePath=false", "-C", str(root), "ls-files", "-s", "-z", "--", *pathspecs]
    p_grep: subprocess.Popen[bytes] | None = None
    p_ls: subprocess.Popen[bytes] | None = None
    try:
        p_grep = subprocess.Popen(grep_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        p_ls = subprocess.Popen(ls_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        grep_out, _ = p_grep.communicate()
        ls_out, _ = p_ls.communicate()
    except OSError:
        return None
    finally:
        _abort_proc(p_grep)
        _abort_proc(p_ls)
    if p_grep.returncode not in (0, 1) or p_ls.returncode != 0:
        return None
    grep_rels = {p for p in grep_out.decode("utf-8", "replace").split("\0") if p.endswith(".swift")}
    sym_rels: list[str] = []
    for entry in ls_out.decode("utf-8", "replace").split("\0"):
        if entry.startswith("120000 "):
            _, sep, rel = entry.partition("\t")
            if sep and rel.endswith(".swift") and rel not in grep_rels:
                sym_rels.append(rel)
    root_str = str(root)
    join = os.path.join
    if sym_rels:
        isfile = os.path.isfile
        for rel in sym_rels:
            if isfile(join(root_str, rel)):
                grep_rels.add(rel)
    return [(Path(join(root_str, rel)), rel) for rel in sorted(grep_rels)]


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

    tracked = tracked_macos_swift_files(root)
    if tracked is not None:
        return tracked

    out = []
    for scan_root in SCAN_ROOTS:
        scan_dir = root / scan_root
        if not scan_dir.is_dir():
            continue
        scan_clean = str(scan_root).rstrip("/")
        init_prefix = "" if not scan_clean or scan_clean == "." else f"{scan_clean}/"
        stack = [(os.fspath(scan_dir), init_prefix)]
        while stack:
            cur, rel_prefix = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in SKIP_DIRS:
                                    stack.append((entry.path, f"{rel_prefix}{name}/"))
                                continue
                        except OSError:
                            continue
                        if name.endswith(".swift"):
                            out.append((Path(entry.path), f"{rel_prefix}{name}"))
            except OSError:
                pass
    return sorted(out, key=lambda pair: pair[1])


def changed_files_in_range(root: Path, changed_range: str) -> set[str]:
    base, _, tip = changed_range.partition("..")
    try:
        out = subprocess.run(
            ["git", "-c", "core.quotePath=false", "-C", str(root), "diff", "--name-only", "--no-renames", "-z", base, tip],
            check=True,
            capture_output=True,
        ).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"check-appkit-init-traps: refused: git diff {changed_range} failed ({error})", file=sys.stderr)
        sys.exit(2)
    return {p for p in out.split("\0") if p.endswith(".swift") and p.startswith(tuple(f"{r}/" for r in SCAN_ROOTS))}


def _extract_class_headers(code: str) -> list[tuple[str, str]]:
    """Extract lightweight (class_name, first_superclass) pairs without parsing init bodies."""
    headers: list[tuple[str, str]] = []
    for match in CLASS_DECL.finditer(code):
        sup = first_superclass(match.group("bases"))
        if not sup:
            continue
        if find_matching(code, match.end() - 1, "{", "}") < 0:
            continue
        headers.append((match.group("name"), sup))
    return headers


def _scan_header_chunk(
    items: list[tuple[str, str]],
) -> list[tuple[str, str, bool, bool, list[tuple[str, str]]]]:
    """Pass 1 worker: read file, strip comments/strings, return (rel, path, has_super, has_super_init, headers)."""
    records: list[tuple[str, str, bool, bool, list[tuple[str, str]]]] = []
    for path_str, rel in items:
        try:
            with open(path_str, "rb") as handle:
                raw_b = handle.read()
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            continue
        if b"class" not in raw_b or b":" not in raw_b or b"{" not in raw_b:
            continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        code = strip_comments_and_strings(text)
        headers = _extract_class_headers(code)
        if headers:
            has_super = "super" in text
            has_super_init = has_super and bool(SUPER_INIT.search(code))
            records.append((rel, path_str, has_super, has_super_init, headers))
    return records


def _extract_infos_chunk(paths: list[str]) -> list[ClassInfo]:
    infos: list[ClassInfo] = []
    for path_str in paths:
        try:
            with open(path_str, "rb") as handle:
                raw_b = handle.read()
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        infos.extend(extract_class_infos(text))
    return infos


def _hits_chunk(
    arg: tuple[list[tuple[str, str]], dict[str, list[ClassInfo]]],
) -> list[str]:
    items, class_map = arg
    out: list[str] = []
    for rel, path_str in items:
        try:
            with open(path_str, "rb") as handle:
                raw_b = handle.read()
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        out.extend(hits_in_source(text, rel, class_map=class_map))
    return out


def _reachable_ancestors(
    header_map: dict[str, list[str]],
    roots: frozenset[str] | set[str],
) -> set[str]:
    """All class names in `header_map` that can transitively reach `roots`."""
    rev: dict[str, list[str]] = {}
    for cls_name, sups in header_map.items():
        for sup in sups:
            rev.setdefault(sup, []).append(cls_name)
    ancestors = set(roots)
    queue = list(roots)
    while queue:
        cur = queue.pop()
        for child in rev.get(cur, ()):
            if child not in ancestors:
                ancestors.add(child)
                queue.append(child)
    return ancestors


def _build_appkit_class_map(
    records: list[tuple[str, str, bool, bool, list[tuple[str, str]]]],
    pool,
    workers: int,
) -> tuple[dict[str, list[ClassInfo]], set[str], set[str]]:
    header_map: dict[str, list[str]] = {}
    for _, _, _, _, headers in records:
        for cls_name, sup in headers:
            header_map.setdefault(cls_name, []).append(sup)
    all_ancestors = _reachable_ancestors(header_map, ALL_SUPERCLASSES)
    copy_ancestors = _reachable_ancestors(header_map, set(COPY_RULES))
    # Only intermediate non-AppKit superclasses of an AppKit subclass need designated_inits populated.
    used_supers = {sup for _, _, _, _, headers in records for _, sup in headers}
    inter_need_inits = (all_ancestors - ALL_SUPERCLASSES) & used_supers
    inter_paths: list[str] = []
    seen_paths: set[str] = set()
    for _, path_str, _, _, headers in records:
        if any(cls_name in inter_need_inits for cls_name, _ in headers):
            if path_str not in seen_paths:
                seen_paths.add(path_str)
                inter_paths.append(path_str)
    detailed: dict[str, list[ClassInfo]] = {}
    if inter_paths:
        if pool is not None and len(inter_paths) >= 32:
            csize = max(16, (len(inter_paths) + workers * 2 - 1) // (workers * 2))
            p_chunks = [inter_paths[i:i + csize] for i in range(0, len(inter_paths), csize)]
            for infos in pool.map(_extract_infos_chunk, p_chunks):
                for info in infos:
                    if info.name in inter_need_inits:
                        detailed.setdefault(info.name, []).append(info)
        else:
            for info in _extract_infos_chunk(inter_paths):
                if info.name in inter_need_inits:
                    detailed.setdefault(info.name, []).append(info)
    class_map: dict[str, list[ClassInfo]] = {}
    for cls_name in all_ancestors:
        if cls_name in detailed:
            class_map[cls_name] = detailed[cls_name]
        elif cls_name in header_map:
            class_map[cls_name] = [ClassInfo(cls_name, sup, frozenset()) for sup in header_map[cls_name]]
    return class_map, all_ancestors, copy_ancestors


def _class_candidate_files(root: Path, explicit: list[str]) -> list[tuple[Path, str]]:
    if not explicit:
        grepped = _git_grep_swift_files(root, ("class",), word=True)
        if grepped is not None:
            return grepped
    return swift_files(root, explicit)


def check_root(
    root: Path,
    explicit: list[str] | None = None,
    changed_range: str = "",
) -> list[str]:
    if changed_range and not explicit:
        changed = changed_files_in_range(root, changed_range)
        if not changed:
            return []
        root_str = str(root)
        targets = [
            (Path(full), rel)
            for rel in sorted(changed)
            for full in (os.path.join(root_str, rel),)
            if os.path.isfile(full)
        ]
        same_file_set = False
    else:
        targets = _class_candidate_files(root, explicit or [])
        same_file_set = True

    workers = min(os.cpu_count() or 1, 8)
    can_fork = (
        workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_header_chunk", None) is _scan_header_chunk
    )

    if same_file_set:
        items = [(str(p), rel) for p, rel in targets]
        if len(items) >= 256 and can_fork:
            try:
                import multiprocessing
                from concurrent.futures import ProcessPoolExecutor

                with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context("fork")) as pool:
                    csize = max(128, (len(items) + workers * 2 - 1) // (workers * 2))
                    chunks = [items[i:i + csize] for i in range(0, len(items), csize)]
                    records: list[tuple[str, str, bool, bool, list[tuple[str, str]]]] = []
                    for chunk_rec in pool.map(_scan_header_chunk, chunks):
                        records.extend(chunk_rec)
                    class_map, all_ancestors, copy_ancestors = _build_appkit_class_map(records, pool, workers)
                    hit_targets = [
                        (rel, path_str)
                        for rel, path_str, has_super, has_super_init, headers in records
                        if has_super and (
                            (has_super_init and any(sup in all_ancestors for _, sup in headers))
                            or any(sup in copy_ancestors for _, sup in headers)
                        )
                    ]
                    if not hit_targets:
                        return []
                    if len(hit_targets) >= 32:
                        hsize = max(16, (len(hit_targets) + workers * 2 - 1) // (workers * 2))
                        hchunks = [(hit_targets[i:i + hsize], class_map) for i in range(0, len(hit_targets), hsize)]
                        findings: list[str] = []
                        for part in pool.map(_hits_chunk, hchunks):
                            findings.extend(part)
                        return findings
                    return _hits_chunk((hit_targets, class_map))
            except (OSError, ValueError):
                pass
        records = _scan_header_chunk(items)
        class_map, all_ancestors, copy_ancestors = _build_appkit_class_map(records, None, 1)
        hit_targets = [
            (rel, path_str)
            for rel, path_str, has_super, has_super_init, headers in records
            if has_super and (
                (has_super_init and any(sup in all_ancestors for _, sup in headers))
                or any(sup in copy_ancestors for _, sup in headers)
            )
        ]
        return _hits_chunk((hit_targets, class_map)) if hit_targets else []

    target_texts: list[tuple[str, str]] = []
    needs_transitive = False
    for path, rel in targets:
        try:
            with open(path, "rb") as handle:
                raw_b = handle.read()
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            continue
        if b"class" not in raw_b or b":" not in raw_b or b"{" not in raw_b:
            continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        target_texts.append((rel, text))
        if not needs_transitive and "super" in text:
            for m in CLASS_DECL.finditer(text):
                sup = first_superclass(m.group("bases"))
                if sup and sup not in ALL_SUPERCLASSES:
                    needs_transitive = True
                    break

    stripped_by_rel: dict[str, str] = {}
    class_map = {}
    if needs_transitive:
        all_class_files = _class_candidate_files(root, [])
        items = [(str(p), rel) for p, rel in all_class_files]
        if len(items) >= 256 and can_fork:
            try:
                import multiprocessing
                from concurrent.futures import ProcessPoolExecutor

                with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context("fork")) as pool:
                    csize = max(128, (len(items) + workers * 2 - 1) // (workers * 2))
                    chunks = [items[i:i + csize] for i in range(0, len(items), csize)]
                    records = []
                    for chunk_rec in pool.map(_scan_header_chunk, chunks):
                        records.extend(chunk_rec)
                    class_map, _, _ = _build_appkit_class_map(records, pool, workers)
            except (OSError, ValueError):
                records = _scan_header_chunk(items)
                class_map, _, _ = _build_appkit_class_map(records, None, 1)
        else:
            records = _scan_header_chunk(items)
            class_map, _, _ = _build_appkit_class_map(records, None, 1)
    else:
        for rel, text in target_texts:
            code = strip_comments_and_strings(text)
            stripped_by_rel[rel] = code
            for info in extract_class_infos(text, code=code):
                class_map.setdefault(info.name, []).append(info)

    findings = []
    for rel, text in target_texts:
        findings.extend(hits_in_source(text, rel, class_map=class_map, code=stripped_by_rel.get(rel)))
    return findings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root (default: repo containing this script)")
    parser.add_argument("--changed-range", default="", help="Only check changed Swift files under the scanned packages in BASE..TIP")
    parser.add_argument("files", nargs="*", help="Optional Swift files to check instead of scanning the packages")
    args = parser.parse_args(argv)
    findings = check_root(args.root, args.files, changed_range=args.changed_range)
    for finding in findings:
        print("appkit-init-trap: " + finding)
    if findings:
        print(f"check-appkit-init-traps: {len(findings)} violation(s).")
        return 1
    print("check-appkit-init-traps: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
