#!/usr/bin/env python3
"""Text fields never draw their own focus ring (cx-ncc.57).

A text field (a text input, a textarea, a contenteditable prompt) is :focus-visible on every
focus, the mouse included, and its box is a plain rectangle inside the rounded control that owns
it (the composer, the New Tab box, a picker's search row). A ring on the field draws a square
inside that control. The shared rule in webviews/src/pages/shared/desktop.css leaves text entry
out of the focus ring; the caret and the owning control's own rounded state (`:focus-within` on
the box, or the field's own border) show focus. This check refuses a new ring on a text field:

  css  a rule whose `:focus` / `:focus-visible` compound names a text field (input, textarea,
       contenteditable, ProseMirror, or a class or id with field / input / search / prompt in
       its name; buttons, checkboxes, radios, ranges, switches excluded) and
       sets a visible `outline` (or outline-width / outline-style / outline-color).
       A universal focus ring (`:focus-visible { outline: ... }`, the shared rule) must name
       `input`, `textarea` and `contenteditable` in its `:not(...)` list, and open menus
       and popovers (`[role="menu"]`, `.ui-popup`), which take focus on open.
  tsx  a Tailwind `focus:` / `focus-visible:` outline or ring utility on an <input> or <textarea>
       (`outline-none` / `ring-0` are fine).

  swift CmuxNext sources: a SwiftUI TextField / SecureField whose modifier chain (the next 8
       lines) has no `.focusEffectDisabled()`, and an AppKit NSTextField / NSSearchField /
       NSSecureTextField / NSTokenField / NSComboBox built in a file that never sets
       `focusRingType = .none` (labels excluded), or a label made selectable (`isSelectable = true`)
       without it. AppKit's and SwiftUI's ring is a system-blue
       rectangle around the field.

A deliberate exception carries `text-focus-allow: <reason>` in a comment on the rule (CSS) or on
the element's line (TSX, Swift). Exits 1 with one line per hit; 0 when clean.

  python3 scripts/cmux-next/check-text-focus-rings.py [--root DIR]
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
TREE = "webviews/src"

FOCUS = re.compile(r":focus(?:-visible)?(?![-\w])")
TEXT_COMPOUND = re.compile(
    r"(?:^|[\s>+~(,])(?:input|textarea)(?![-\w])|contenteditable|ProseMirror|role=\"?(?:textbox|searchbox)"
    r"|[.#][-\w]*(?:field|input|search|prompt)[-\w]*",
    re.I,
)
NOT_TEXT = re.compile(
    r"checkbox|radio|range|switch|toggle|slider|swatch|color|file\b|type=\"?(?:button|submit|reset|image)"
    r"|button|btn|chip|clear|cancel|icon",
    re.I,
)
VISIBLE_OUTLINE = re.compile(r"outline\s*:\s*(?!\s*(?:(?:none|0)(?:px)?\s*)+(?:!important)?\s*$)([^;]+)", re.I)
OUTLINE_PART = re.compile(r"outline-(?:width|style|color)\s*:\s*(?!\s*(?:none|0)(?:px)?\s*(?:!important)?\s*$)[^;]+", re.I)
ALLOW = "text-focus-allow:"
# A compound that is only the focus pseudo-class (plus :not/:is filters): `:focus-visible`,
# `*:focus`, `:focus-visible:not(...)`, `.page :focus-visible`.
UNIVERSAL = re.compile(r"^\*?:focus")

TSX_FIELD = re.compile(r"<(?:input|textarea)\b[^>]*?className=(?:\"([^\"]*)\"|\{`([^`]*)`\})", re.S)
TSX_RING = re.compile(
    r"(?<![-\w])(?:focus|focus-visible):(?:outline(?!-none)(?:-[-\w\[\]./%]+)?|ring(?!-0\b|-offset|-transparent)(?:-[-\w\[\]./%]+)?)(?![-\w])"
)


def split_list(selector: str) -> list[str]:
    """Split a selector list on its top-level commas (not the ones inside :not(...) or :is(...))."""
    parts, depth, start = [], 0, 0
    for index, char in enumerate(selector):
        if char in "([":
            depth += 1
        elif char in ")]":
            depth -= 1
        elif char == "," and depth == 0:
            parts.append(selector[start:index])
            start = index + 1
    parts.append(selector[start:])
    return parts


def focus_compound(selector: str) -> str:
    """The compound selector that carries :focus: from the last top-level combinator before it to
    the end of that compound (parentheses, as in :not(a, b c), never split it)."""
    match = FOCUS.search(selector)
    if not match:
        return selector.strip()
    depth, begin = 0, 0
    for index, char in enumerate(selector[: match.start()]):
        if char in "([":
            depth += 1
        elif char in ")]":
            depth -= 1
        elif depth == 0 and char in " >+~":
            begin = index + 1
    depth, finish = 0, len(selector)
    for index in range(match.start(), len(selector)):
        char = selector[index]
        if char in "([":
            depth += 1
        elif char in ")]":
            depth -= 1
        elif depth == 0 and char in " >+~":
            finish = index
            break
    return selector[begin:finish].strip()


_NOT_WHERE_RE = re.compile(r":(?:not|where)\(")
_BRACE_RE = re.compile(r"[{}]")
_CSS_COMMENT_RE = re.compile(r"/\*.*?\*/", re.S)
_HAS_FOCUS_RE = re.compile(r":has\([^)]*:focus")


def _iter_css_rules(text: str):
    r"""Linear O(N) equivalent of re.finditer(r'([^{}]+)\{([^{}]*)\}', text) without O(N^2) backtracking
    on nested @media/@supports/@layer blocks. Yields (selector_raw, body, body_start)."""
    prev_brace = -1
    open_pos = -1
    for m in _BRACE_RE.finditer(text):
        pos = m.start()
        if text[pos] == "{":
            if open_pos >= 0:
                prev_brace = open_pos
            open_pos = pos
        else:
            if open_pos > prev_brace + 1:
                yield text[prev_brace + 1 : open_pos], text[open_pos + 1 : pos], open_pos + 1
            open_pos = -1
            prev_brace = pos


def strip_not(compound: str) -> str:
    """The compound without its :not(...) and :where(...) arguments (they exclude, never select)."""
    if ":not(" not in compound and ":where(" not in compound:
        return compound
    out, index = [], 0
    while index < len(compound):
        match = _NOT_WHERE_RE.match(compound, index)
        if not match:
            out.append(compound[index])
            index += 1
            continue
        depth, index = 1, match.end()
        while index < len(compound) and depth:
            depth += {"(": 1, ")": -1}.get(compound[index], 0)
            index += 1
    return "".join(out)


def css_hits(path: str, text: str):
    if "/*" not in text and (":focus" not in text or "outline" not in text.lower()):
        return
    # Keep comments' positions so an allow note on the rule is found.
    for selector_raw, body, body_start in _iter_css_rules(text):
        if ":focus" not in selector_raw and "/*" not in selector_raw:
            continue
        if ALLOW in selector_raw or ALLOW in body:
            continue
        selector = (_CSS_COMMENT_RE.sub("", selector_raw) if "/*" in selector_raw else selector_raw).strip()
        if not FOCUS.search(selector):
            continue
        clean = _CSS_COMMENT_RE.sub("", body) if "/*" in body else body
        if "outline" not in clean.lower():
            continue
        declarations = [d.strip() for d in clean.split(";")]
        ring = [d for d in declarations if VISIBLE_OUTLINE.fullmatch(d) or OUTLINE_PART.fullmatch(d)]
        if not ring:
            continue
        for part in split_list(selector):
            if not FOCUS.search(part) or ":focus-within" in focus_compound(part):
                continue
            # A ring drawn by an ancestor or a pseudo-element (`.dot:has(input:focus-visible)::before`)
            # is not on the field.
            if _HAS_FOCUS_RE.search(part) or "::" in part.split(":focus")[-1]:
                continue
            compound = focus_compound(part)
            if UNIVERSAL.match(compound):
                # A ring for every focused element (desktop.css's shared rule): it must leave text
                # entry out, or every text field draws a square inside its box.
                if not all(name in compound for name in ("input", "textarea", "contenteditable")):
                    line = text.count("\n", 0, body_start) + 1
                    yield line, part.strip(), ring[0] + " on every element, text fields included"
                # An open menu or popover takes focus so its keys work; a ring drew a square
                # around the whole menu (Leo 2026-10-11). A list that takes Tab focus keeps it.
                elif not all(name in compound for name in ('[role="menu"]', ".ui-popup")):
                    line = text.count("\n", 0, body_start) + 1
                    yield line, part.strip(), ring[0] + " on every element, open menus included"
                continue
            selecting = strip_not(compound)
            if TEXT_COMPOUND.search(" " + selecting) and not NOT_TEXT.search(selecting):
                line = text.count("\n", 0, body_start) + 1
                yield line, part.strip(), ring[0]


def tsx_hits(text: str):
    for match in TSX_FIELD.finditer(text):
        classes = match.group(1) or match.group(2) or ""
        ring = TSX_RING.search(classes)
        if not ring:
            continue
        line_start = text.rfind("\n", 0, match.start()) + 1
        line_end = text.find("\n", match.end())
        if ALLOW in text[line_start : line_end if line_end != -1 else len(text)]:
            continue
        yield text.count("\n", 0, match.start()) + 1, ring.group(0)


SWIFT_TREE = "Packages/macOS/CmuxNext/Sources"
# What this check reads. scripts/web_lint_prepush.py runs it alone when a push touches one (declared_inputs()).
INPUTS = (TREE, f"{SWIFT_TREE}/**/*.swift")
SWIFTUI_FIELD = re.compile(r"(?<![\w.])(?:TextField|SecureField)\s*\(")
APPKIT_FIELD = re.compile(
    r"(?<![\w.])(?:NSTextField|NSSearchField|NSSecureTextField|NSTokenField|NSComboBox)\s*\("
    r"(?!\s*(?:labelWithString|wrappingLabelWithString|labelWithAttributedString)\b)"
)

SELECTABLE = re.compile(r"(?<![\w.])(\w+)\.isSelectable\s*=\s*true\b")
_SWIFT_STR_RE = re.compile(r'"(?:[^"\\]|\\.)*"')
_SWIFTUI_TYPE_DECL_RE = re.compile(r"\b(?:struct|class|enum|extension)\s+\w*(?:TextField|SecureField)")
_FOCUS_EFFECT_DISABLED_RE = re.compile(r"\.focusEffectDisabled\(\s*\)")
_APPKIT_BOUND_RE = re.compile(r"(?:let|var)?\s*(\w+)\s*(?::\s*[\w.]+)?\s*=\s*(?:\w+\s*\?\s*)?[\w.]*$")
_FOCUS_RING_NONE_RE = re.compile(r"focusRingType\s*=\s*\.none")
_SWIFT_NEEDLES = ("TextField", "SecureField", "NSSearchField", "NSTokenField", "NSComboBox", ".isSelectable")
_SWIFT_NEEDLES_B = tuple(s.encode("ascii") for s in _SWIFT_NEEDLES)


def _has_swift_needle_b(raw: bytes) -> bool:
    if b"Field" in raw:
        if (
            b"TextField" in raw
            or b"SecureField" in raw
            or b"NSSearchField" in raw
            or b"NSTokenField" in raw
        ):
            return True
    return b"NSComboBox" in raw or b".isSelectable" in raw


_SWIFT_NEEDLE_RE = re.compile(
    r"TextField|SecureField|NSSearchField|NSTokenField|NSComboBox|\.isSelectable"
)


def _has_swift_needle(text: str) -> bool:
    return (
        "TextField" in text
        or "SecureField" in text
        or "NSSearchField" in text
        or "NSTokenField" in text
        or "NSComboBox" in text
        or ".isSelectable" in text
    )


def swift_hits(text: str):
    """SwiftUI fields without .focusEffectDisabled() in their own modifier chain (up to 8 lines, never
    past the next field), and AppKit editable fields whose bound name never gets
    `<name>.focusRingType = .none` in the file."""
    if not _has_swift_needle(text):
        return
    lines = text.split("\n")
    prev_pos = 0
    index = 0
    last_checked = -1
    for nm in _SWIFT_NEEDLE_RE.finditer(text):
        pos = nm.start()
        index += text.count("\n", prev_pos, pos)
        prev_pos = pos
        if index == last_checked:
            continue
        last_checked = index
        line = lines[index]
        if ALLOW in line:
            continue
        code = _SWIFT_STR_RE.sub('""', line.split("//", 1)[0])
        sui = SWIFTUI_FIELD.search(code)
        if sui and not _SWIFTUI_TYPE_DECL_RE.search(code):
            chain = [code[sui.end() :]]
            for following in lines[index + 1 : index + 9]:
                if SWIFTUI_FIELD.search(following.split("//", 1)[0]):
                    break
                chain.append(following)
            if not _FOCUS_EFFECT_DISABLED_RE.search("\n".join(chain)):
                yield index + 1, "a SwiftUI text field without .focusEffectDisabled()"
        match = APPKIT_FIELD.search(code)
        if match:
            bound = _APPKIT_BOUND_RE.search(code[: match.start()])
            name = bound.group(1) if bound else None
            if name and re.search(rf"\b{re.escape(name)}\.focusRingType\s*=\s*\.none", text):
                continue
            if name is None and _FOCUS_RING_NONE_RE.search(text):
                continue  # an unbound field (an argument): the file-level setting is the best signal
            yield index + 1, f"an AppKit text field ({name or 'unbound'}) without focusRingType = .none"
        # A selectable label takes the keyboard on a click and draws the same ring (cx-ncc.88);
        # an NSTextView draws none.
        selectable = SELECTABLE.search(code)
        if selectable:
            name = selectable.group(1)
            if re.search(rf"\b{re.escape(name)}\s*(?::\s*NSTextView\b|=\s*NSTextView\s*\()", text):
                continue
            if re.search(rf"\b{re.escape(name)}\.focusRingType\s*=\s*\.none", text):
                continue
            yield index + 1, f"a selectable AppKit label ({name}) without focusRingType = .none"



_RING_ROOT = ""


def _scan_ring_chunk(items: list[tuple[str, str]]) -> list[str]:
    out: list[str] = []
    root = _RING_ROOT
    for kind, path in items:
        with open(path, "rb") as handle:
            raw = handle.read()
        if kind == "css":
            if b"/*" not in raw and (
                b":focus" not in raw or (b"outline" not in raw and b"outline" not in raw.lower())
            ):
                continue
            text = raw.decode("utf-8", errors="replace")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            rel = None
            for line, selector, ring in css_hits(path, text):
                if rel is None:
                    rel = os.path.relpath(path, root)
                out.append(f"{rel}:{line}: `{selector}` sets `{ring}` on a focused text field")
        elif kind == "tsx":
            if (b"<input" not in raw and b"<textarea" not in raw) or b"focus" not in raw:
                continue
            text = raw.decode("utf-8", errors="replace")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            rel = None
            for line, utility in tsx_hits(text):
                if rel is None:
                    rel = os.path.relpath(path, root)
                out.append(f"{rel}:{line}: `{utility}` on a text field")
        else:
            if not _has_swift_needle_b(raw):
                continue
            text = raw.decode("utf-8", errors="replace")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            rel = None
            for line, what in swift_hits(text):
                if rel is None:
                    rel = os.path.relpath(path, root)
                out.append(f"{rel}:{line}: {what}")
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=REPO)
    args = parser.parse_args()
    tree = os.path.join(args.root, TREE)
    if not os.path.isdir(tree):
        print(f"check-text-focus-rings: no {TREE} under {args.root}", file=sys.stderr)
        return 2
    swift_tree = os.path.join(args.root, SWIFT_TREE)
    if not os.path.isdir(swift_tree):
        print(f"check-text-focus-rings: no {SWIFT_TREE} under {args.root}", file=sys.stderr)
        return 2
    items: list[tuple[str, str]] = []
    web_skip = {"node_modules", "dist", "generated"}
    stack = [tree]
    while stack:
        directory = stack.pop()
        subdirs: list[tuple[str, str]] = []
        web_entries: list[tuple[str, bool, str]] = []
        try:
            with os.scandir(directory) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        if not entry.is_symlink() and name not in web_skip:
                            subdirs.append((name, entry.path))
                        continue
                    is_css = name.endswith(".css")
                    if is_css or (name.endswith(".tsx") and ".test." not in name):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        web_entries.append((name, is_css, entry.path))
        except OSError:
            continue
        subdirs.sort(reverse=True)
        stack.extend(p for _, p in subdirs)
        web_entries.sort()
        for _, is_css, path in web_entries:
            items.append(("css" if is_css else "tsx", path))
    swift_skip = {".build", "generated"}
    stack = [swift_tree]
    while stack:
        directory = stack.pop()
        subdirs = []
        swift_entries: list[tuple[str, str]] = []
        try:
            with os.scandir(directory) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        if not entry.is_symlink() and name not in swift_skip:
                            subdirs.append((name, entry.path))
                        continue
                    if not name.endswith(".swift"):
                        continue
                    try:
                        if not entry.is_file(follow_symlinks=True):
                            continue
                    except OSError:
                        continue
                    swift_entries.append((name, entry.path))
        except OSError:
            continue
        subdirs.sort(reverse=True)
        stack.extend(p for _, p in subdirs)
        swift_entries.sort()
        for _, path in swift_entries:
            items.append(("swift", path))
    global _RING_ROOT
    _RING_ROOT = args.root
    workers = min(os.cpu_count() or 1, 16)
    try:
        if (len(items) >= 128 and workers >= 2 and sys.platform != "win32"
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_scan_ring_chunk", None) is _scan_ring_chunk):
            import multiprocessing
            chunk_size = max(64, (len(items) + workers * 4 - 1) // (workers * 4))
            chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    hits = [hit for group in pool.map(_scan_ring_chunk, chunks) for hit in group]
            except (OSError, ValueError):
                hits = _scan_ring_chunk(items)
        else:
            hits = _scan_ring_chunk(items)
    finally:
        _RING_ROOT = ""
    for hit in hits:
        print(hit)
    if hits:
        print(
            f"check-text-focus-rings: {len(hits)} focus ring(s) on text fields. A text field shows focus "
            "through its caret and its owning control's rounded `:focus-within` state, never a ring of "
            "its own (webviews/src/pages/shared/desktop.css). Mark a deliberate exception "
            f"`{ALLOW} <reason>`.",
            file=sys.stderr,
        )
        return 1
    print("check-text-focus-rings: no focus ring on a text field")
    return 0


if __name__ == "__main__":
    sys.exit(main())
