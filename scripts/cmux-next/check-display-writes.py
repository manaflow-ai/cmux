#!/usr/bin/env python3
"""A display hook writes layers only (the display-pass audit, 2026-12-07).

AppKit displays a window in two steps inside one Core Animation commit: `-[NSWindow displayIfNeeded]` lays out
and hands each marked view's mark to its layer, then Core Animation displays the layers, and only there do the
view's hooks run: `viewWillDraw()` and then `updateLayer()` or `draw(_:)` (both under `-[NSViewBackingLayer
display]`). A view marked from inside one of them (its own `needsDisplay`, an image view's tint, a label's color,
`isHidden`, `needsLayout`, `addSubview`) registers its window again, so the same commit runs AppKit's display
cycle a second time and, with it, a walk of every layer of every window of the app. In an idle sidebar flick that
walk was 649 of 2,321 busy main-thread samples (28%). Counted on macOS 27.2.1 with a one-file AppKit probe: a mark
made in `viewWillDraw()` costs the same second pass as one made in `updateLayer()`; a mark made where the state
changes, or in `layout()`, costs none.

So a view is written where its state changes (its setter, `configure`, `layout()`,
`viewDidChangeEffectiveAppearance`), and these hooks keep to the view's own layers:
  a view's `updateLayer()`, `viewWillDraw()`, `draw(_:)`; a cell's draw methods; a layer's `display()`,
  `layoutSublayers()`, `draw(in:)`; a layer delegate's `display(_:)`, `layoutSublayers(of:)`, `draw(_:in:)`.

This guard reads each hook in Packages/macOS/CmuxNext/Sources and the functions of its type that it calls by
bare name (helpers of the class, its superclasses and its subclasses' overrides, four calls deep). It fails on:
  - `needsDisplay = true`, `needsLayout = true`, `needsUpdateConstraints = true`, `setNeedsDisplay(rect)` on a
    view, `invalidateIntrinsicContentSize()`;
  - `addSubview(`, `addArrangedSubview(`, `insertArrangedSubview(`, `removeArrangedSubview(`,
    `removeFromSuperview()`, `setFrameSize(`, `setFrameOrigin(`;
  - `NSLayoutConstraint.activate(` / `.deactivate(`, a constraint's `isActive =` or `constant =`;
  - the compare-first setters `setTint(`, `setColor(`, `setString(`, `setFont(` (they mark when the value changed);
  - `contentTintColor =`, `textColor =`, `image =`, `stringValue =`, `attributedStringValue =`,
    `attributedTitle =`, `placeholderString =`, `placeholderAttributedString =`, unless the receiver is a layer;
  - `isHidden =`, `frame =`, `font =` on a receiver the type declares as a view, and bare in a view's own hook
    (a layer has these too: on a layer, or on a receiver this guard cannot name, they pass);
  - a property or method of one of the repo's own views whose body does one of the above (`rim.look = ...` when
    `look`'s `didSet` sets `needsDisplay`). A repo type's property that only paints its own layers passes
    (`DisclosureChevronView.contentTintColor`).
Not read: `alphaValue` (it sets the layer's opacity and marks nothing); a closure that captures `[weak self]` or
`[unowned self]`, a `Task { }` and a dispatched block (they run after the hook returned); a receiver whose type
the guard cannot name (a closure argument, a parameter, `a.b.c`). The tests that display a view once and expect
its window to ask for no second display are the oracle for those.

Blind spots, by name (the audit found them by reading; no pattern here can):
  - `PageWebView.updateLayer()` (CmuxNextPages/PageWebView.swift): `applyTheme()` rebuilds the page's theme and can
    evaluate script in the page on every display;
  - `VaultHostView.updateLayer()` (CmuxNextApp/Vault/VaultHostView.swift): `resolveColors()` writes SwiftUI state
    (`appearanceState.colors`) behind a compare;
  - an `NSTextField` that redisplays marks its own private label view while its layer displays (macOS 27.2.1),
    wherever its text or color was set. A label that changes often is a `ChromeLabel`, which is not a text field.

A line that is not a view write says why on the line: `// display-write-allow: <reason>`.

Overrides that predate the rule are counted per FILE in scripts/cmux-next/display-writes-baseline.tsv. A file
with more matching lines than its row, or with matches and no row, fails. A file with fewer only prints a note
to lower the row (exit 0): the pre-push hook judges a push against the installed copy of the baseline, and a fix
must never wait on this file. The counts only go down, to zero.

It runs through prepush-gate.py. An error in the guard itself prints a warning and passes (fail open). Its rules
are tested by scripts/cmux-next/tests/check-display-writes.test.sh, which tests/test_cmux_next_prepush_gate.py
runs.

Usage: scripts/cmux-next/check-display-writes.py [repo-root] [--list] [--write-baseline]
  --list            print every matching line with the hook that reaches it, and exit 0.
  --write-baseline  write the baseline from the tree (rows keep their reasons) and exit 0.
"""

from __future__ import annotations

import contextlib
import functools
import multiprocessing
import os
import re
import sys
import threading

SOURCES = os.path.join("Packages", "macOS", "CmuxNext", "Sources")
BASELINE = "scripts/cmux-next/display-writes-baseline.tsv"
DEFAULT_WHY = "predates the rule (display-pass audit 2026-12-07): write the view where its state changes"
ALLOW = re.compile(r"//\s*display-write-allow:\s*\S")
DEPTH = 4  # helpers of the hook's own type, by bare name
NESTING = 6  # members of other views, one inside the next

MODIFIERS = r"(?:(?:public|open|package|internal|private|fileprivate|final|nonisolated|@objc|@MainActor)\s+)*"
OVERRIDE = MODIFIERS + r"override\s+" + MODIFIERS
# (what `self` is when the type cannot be named, label, declaration)
HOOKS = (
    ("view", "updateLayer()", re.compile(OVERRIDE + r"func\s+updateLayer\s*\(\s*\)")),
    ("view", "viewWillDraw()", re.compile(OVERRIDE + r"func\s+viewWillDraw\s*\(\s*\)")),
    ("view", "draw(_:)", re.compile(OVERRIDE + r"func\s+draw\s*\(\s*_\s+\w+\s*:\s*(?:NS|CG)Rect\s*\)")),
    ("cell", "cell draw", re.compile(OVERRIDE + r"func\s+draw(?:Interior|Bezel|Title|Image|Knob|Bar)?\s*\(\s*"
                                     r"(?:withFrame|with|_\s+\w+\s*:\s*NSAttributedString|image)\b")),
    ("layer", "display()", re.compile(OVERRIDE + r"func\s+display\s*\(\s*\)")),
    ("layer", "layoutSublayers()", re.compile(OVERRIDE + r"func\s+layoutSublayers\s*\(\s*\)")),
    ("layer", "draw(in:)", re.compile(OVERRIDE + r"func\s+draw\s*\(\s*in\s+\w+\s*:\s*CGContext\s*\)")),
    ("", "display(_ layer:)", re.compile(r"func\s+display\s*\(\s*_\s+\w+\s*:\s*CALayer\s*\)")),
    ("", "layoutSublayers(of:)", re.compile(r"func\s+layoutSublayers\s*\(\s*of\s+\w+\s*:\s*CALayer\s*\)")),
    ("", "draw(_ layer:in:)", re.compile(r"func\s+draw\s*\(\s*_\s+\w+\s*:\s*CALayer\s*,\s*in\s+\w+\s*:\s*CGContext\s*\)")),
)
_HOOK_GUARDS = (
    ("override", "updateLayer"),
    ("override", "viewWillDraw"),
    ("override", "draw"),
    ("override", "draw"),
    ("override", "display"),
    ("override", "layoutSublayers"),
    ("override", "draw"),
    ("CALayer", "display"),
    ("CALayer", "layoutSublayers"),
    ("CALayer", "draw"),
)
_TYPE_KW = re.compile(r"\b(?:class|extension|struct|enum|actor|protocol)\s")
_DECL_KW_RE = re.compile(r"\b(?:let|var)\s+")
_GUARD_IF_RE = re.compile(r"\s*(?:guard|if|case|for|while)\b")
_MADE_RE = re.compile(r"\s*=\s*(?:try[?!]?\s+)?(?:\[\s*)?([A-Z]\w*)(?:\]\s*)?(?:\.([a-z_]\w*))?\s*\(")


@functools.lru_cache(maxsize=None)
def _id_word_re(identifier: str) -> re.Pattern[str]:
    return re.compile(re.escape(identifier) + r"\b")


@functools.lru_cache(maxsize=None)
def _local_mention_re(identifier: str) -> re.Pattern[str]:
    return re.compile(r"^[^\n]*\b(?:let|var)\s[^\n]*\b" + re.escape(identifier) + r"\b[^\n]*", re.M)


@functools.lru_cache(maxsize=None)
def _prop_decl_re(identifier: str) -> re.Pattern[str]:
    return re.compile(
        r"^[ \t]*(?:(?:@\w+(?:\([^)\n]*\))?|[a-z]+(?:\(set\))?)[ \t]+)*(?:let|var)\s[^\n]*\b"
        + re.escape(identifier) + r"\b[^\n]*",
        re.M,
    )


@functools.lru_cache(maxsize=None)
def _local_decl_re(name: str) -> re.Pattern[str]:
    return re.compile(r"\b(?:let|var)\s+" + re.escape(name) + r"\b")


@functools.lru_cache(maxsize=None)
def _member_fn_re(name: str) -> re.Pattern[str]:
    return re.compile(r"\bfunc\s+" + re.escape(name) + r"\s*(?:<[^>\n]*>)?\s*\(")


@functools.lru_cache(maxsize=None)
def _member_var_re(name: str) -> re.Pattern[str]:
    return re.compile(r"\bvar\s+" + re.escape(name) + r"\b")


@functools.lru_cache(maxsize=None)
def _factory_fn_re(name: str) -> re.Pattern[str]:
    return re.compile(r"\bfunc\s+" + re.escape(name) + r"\s*\([^{\n]*->\s*([A-Z]\w*)")
# Every hook declaration holds one of these words: a file without them has no hook.
TRIGGERS = ("updateLayer", "viewWillDraw", "func draw", "func display", "layoutSublayers")

TOKEN = re.compile(r'"""(?:\\.|[^\\])*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/|[{}]', re.S)
TYPE_DECL = re.compile(
    r"^[ \t]*(?:@[\w.]+(?:\([^)\n]*\))?\s+)*(?:(?:public|private|fileprivate|internal|open|final|nonisolated|package|indirect)\s+)*"
    r"(class|extension|struct|enum|actor|protocol)\s+(?!func\b|var\b|let\b|subscript\b)([A-Za-z_][\w.]*)"
    r"(?:<[^>{\n]*>)?(?:\s*:\s*([A-Za-z_][\w.]*))?", re.M)
STRING = re.compile(r'"(?:\\.|[^"\\])*"')

# A line that marks a view whatever its receiver.
MARKS = re.compile(
    r"\bneeds(?:Display|Layout|UpdateConstraints)\s*=\s*true\b"
    r"|\binvalidateIntrinsicContentSize\(\s*\)"
    r"|\b(?:addSubview|addArrangedSubview|insertArrangedSubview|removeArrangedSubview|setFrameSize|setFrameOrigin)\("
    r"|\bremoveFromSuperview\(\s*\)"
    r"|\bNSLayoutConstraint\.(?:activate|deactivate)\("
    r"|\.(?:isActive|constant)\s*=(?!=)"
    r"|\.(?:setTint|setColor|setString|setFont)\(")
# A property only a view (or its cell) has, and one a layer has too.
STRICT = frozenset(("contentTintColor", "stringValue", "attributedStringValue", "attributedTitle", "placeholderString",
                    "placeholderAttributedString", "textColor", "image"))
LOOSE = frozenset(("isHidden", "frame", "font"))
RECEIVER = r"(?P<recv>(?:[A-Za-z_][\w]*|\$\d+)(?:\[[^\]\n]*\])?[?!]?(?:\.[A-Za-z_]\w*(?:\[[^\]\n]*\])?[?!]?)*)"
MEMBER_WRITE = re.compile(RECEIVER + r"\.(?P<name>[a-z_]\w*)\s*=(?!=)")
MEMBER_CALL = re.compile(RECEIVER + r"\.(?P<name>[a-z_]\w*)\s*\((?P<arg>\s*[^)\s])?")
BARE_WRITE = re.compile(r"(?:^|[{;]|\bin\b|\belse\b)\s*(?P<name>[a-z_]\w*)\s*=(?!=)")
BARE_CALL = re.compile(r"(?<![.\w$])(?P<name>[a-z_]\w*)\s*\((?P<arg>\s*[^)\s])?")
# A closure that runs after the hook returned.
ESCAPING = re.compile(
    r"(?P<capture>\{)\s*(?:@\w+\s+)?\[[^\]\n]*\b(?:weak|unowned)\b[^\]\n]*\]"
    r"|\bTask\s*(?:\.detached\s*)?(?:\([^)\n]*\)\s*)?\{"
    r"|\.async(?:After)?\s*(?:\([^{\n]*\)\s*)?\{")
APPKIT_VIEW = re.compile(
    r"^(?:NS\w*(?:View|Field|Button|Control|Box|Scroller|Slider|Switch|Indicator|Stepper|Picker|Well)|NSText|WKWebView|MTKView)$")
APPKIT_CELL = re.compile(r"^NS\w*Cell$")
LAYER = re.compile(r"^\w*Layer$")
LAYER_PARTS = frozenset(("layer", "sublayers", "superlayer", "mask", "presentation", "model"))
NOT_CALLS = frozenset((
    "if", "guard", "switch", "for", "while", "return", "super", "init", "func", "catch", "defer", "in", "case", "let",
    "var", "updateLayer", "viewWillDraw", "draw", "display", "layoutSublayers", "min", "max", "abs", "zip", "print",
    "precondition", "assert", "fatalError", "stride", "round", "ceil", "floor", "performWithTheme",
    "withExtendedLifetime", "type", "unsafeBitCast", "unsafeDowncast",
))


def without_block_comments(text: str) -> str:
    """TEXT with block comments blanked (newlines kept), so names and braces inside them do not count."""
    if "/*" not in text:
        return text
    return TOKEN.sub(lambda m: re.sub(r"[^\n]", " ", m.group()) if m.group().startswith("/*") else m.group(), text)


def body_at(text: str, start: int) -> tuple[int, int] | None:
    """(open, close) offsets of the first brace body at or after START; strings and comments are skipped."""
    depth, opened = 0, -1
    for match in TOKEN.finditer(text, start):
        token = match.group()
        if token == "{":
            if depth == 0:
                opened = match.start()
            depth += 1
        elif token == "}":
            if depth == 0:
                return None
            depth -= 1
            if depth == 0:
                return opened, match.start()
    return None


def declared_after(line: str, identifier: str) -> str | None:
    """What follows IDENTIFIER where a `let`/`var` LINE declares it, alone or in its list (`let a = A(), b = B()`).
    None when the line only mentions it (an argument label, a use)."""
    keyword = _DECL_KW_RE.search(line)
    if not keyword:
        return None
    name = _id_word_re(identifier)
    depth, at, declarator = 0, keyword.end(), True
    while at < len(line):
        if declarator:
            found = name.match(line, at)
            if found:
                return line[found.end():]
            declarator = False
        char = line[at]
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
        elif char == "," and depth == 0:
            declarator = True
            at += 1
            while at < len(line) and line[at] == " ":
                at += 1
            continue
        at += 1
    return None


def module_of(rel: str) -> str:
    parts = rel.split("/")
    return parts[parts.index("Sources") + 1] if "Sources" in parts[:-1] else ""


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    """Yield a bounded fork pool, closing/joining on normal exit and terminating/joining on BaseException."""
    if workers < 2 or not hasattr(os, "fork"):
        yield None
        return
    try:
        pool = multiprocessing.get_context("fork").Pool(processes=workers)
    except (OSError, ValueError):
        yield None
        return
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


def _has_trigger(text: str) -> bool:
    return (
        "updateLayer" in text
        or "viewWillDraw" in text
        or "func draw" in text
        or "func display" in text
        or "layoutSublayers" in text
    )


def _may_have_type_or_trigger_b(raw: bytes) -> bool:
    return (
        b"class" in raw
        or b"extension" in raw
        or b"struct" in raw
        or b"enum" in raw
        or b"actor" in raw
        or b"protocol" in raw
        or b"updateLayer" in raw
        or b"viewWillDraw" in raw
        or b"func draw" in raw
        or b"func display" in raw
        or b"layoutSublayers" in raw
    )


class _LazyTextMap(dict):
    """Caches block-comment-stripped file text on demand for files without display hooks."""

    def __init__(self, paths: dict[str, str]) -> None:
        super().__init__()
        self._paths = paths

    def __missing__(self, rel: str) -> str:
        path = self._paths[rel]
        with open(path, encoding="utf-8", errors="replace") as handle:
            text = without_block_comments(handle.read())
        self[rel] = text
        return text


_LOAD_WORK: list[tuple[str, str]] | None = None


def _load_swift_slice(
    bounds: tuple[int, int],
) -> list[tuple[str, str, str | None, list[tuple[str, str, int, str | None]]]]:
    work = _LOAD_WORK
    assert work is not None
    return _load_swift_chunk(work[bounds[0]:bounds[1]])


def _load_swift_chunk(
    items: list[tuple[str, str]],
) -> list[tuple[str, str, str | None, list[tuple[str, str, int, str | None]]]]:
    out = []
    for path, rel in items:
        try:
            with open(path, "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        if not _may_have_type_or_trigger_b(raw):
            out.append((rel, path, None, []))
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        text = without_block_comments(text)
        decls: list[tuple[str, str, int, str | None]] = []
        seen_starts: set[int] = set()
        for kw in _TYPE_KW.finditer(text):
            line_start = text.rfind("\n", 0, kw.start()) + 1
            if line_start in seen_starts:
                continue
            seen_starts.add(line_start)
            match = TYPE_DECL.match(text, line_start)
            if not match:
                continue
            kind, name, inherits = match.group(1), match.group(2).rsplit(".", 1)[-1], match.group(3)
            decls.append((name, kind, match.end(), inherits))
        # Only ship source text over IPC for files containing a display hook trigger; helper/superclass
        # files are read lazily on demand via _LazyTextMap.
        out.append((rel, path, text if _has_trigger(text) else None, decls))
    return out


class Tree:
    """The Swift sources: each file's text, where each type is declared, and each class's superclass."""

    def __init__(self, root: str) -> None:
        self._paths: dict[str, str] = {}
        self.text: dict[str, str] = _LazyTextMap(self._paths)
        self._trigger_rels: list[str] = []
        self.file_decls: dict[str, list[tuple[str, str, int]]] = {}  # file -> (name, kind, end of the declaration)
        self.by_name: dict[str, dict[str, list[tuple[str, int, str]]]] = {}  # name -> module -> (file, end, kind)
        self.parent: dict[tuple[str, str], str] = {}
        self.children: dict[str, set[tuple[str, str]]] = {}
        self._file_types: dict[str, list[tuple[int, int, str]]] = {}
        self._spans: dict[tuple[str, str], list[tuple[str, int, int]]] = {}
        self._declared: dict[tuple[tuple[str, str], str], str] = {}
        self._marks: dict[tuple[tuple[str, str], str, bool], bool | None] = {}
        self._nesting = 0
        base = os.path.join(root, SOURCES)
        root_prefix = root.rstrip(os.sep) + os.sep
        prefix_len = len(root_prefix)
        work: list[tuple[str, str]] = []
        if os.path.isdir(base):
            stack = [base]
            while stack:
                dirpath = stack.pop()
                subdirs: list[tuple[str, str]] = []
                swift_entries: list[tuple[str, str]] = []
                try:
                    with os.scandir(dirpath) as it:
                        for entry in it:
                            name = entry.name
                            try:
                                is_dir = entry.is_dir(follow_symlinks=True)
                            except OSError:
                                continue
                            if is_dir:
                                if not entry.is_symlink():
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
                    rel = (
                        path[prefix_len:].replace(os.sep, "/")
                        if path.startswith(root_prefix)
                        else os.path.relpath(path, root).replace(os.sep, "/")
                    )
                    work.append((path, rel))
        loaded: list[tuple[str, str, str | None, list[tuple[str, str, int, str | None]]]] = []
        workers = min(os.cpu_count() or 1, 8)
        if (
            len(work) >= 256
            and workers >= 2
            and getattr(sys.modules.get(__name__), "_load_swift_slice", None) is _load_swift_slice
            and threading.active_count() == 1
        ):
            global _LOAD_WORK
            batch = max(64, len(work) // (workers * 4))
            bounds = [(i, min(i + batch, len(work))) for i in range(0, len(work), batch)]
            prev_work = _LOAD_WORK
            _LOAD_WORK = work
            try:
                with _managed_fork_pool(workers) as pool:
                    if pool is not None:
                        for part in pool.map(_load_swift_slice, bounds):
                            loaded.extend(part)
                    else:
                        loaded = _load_swift_chunk(work)
            finally:
                _LOAD_WORK = prev_work
        else:
            loaded = _load_swift_chunk(work)
        for rel, path, text, raw_decls in loaded:
            self._paths[rel] = path
            if text is not None:
                self.text[rel] = text
                self._trigger_rels.append(rel)
            module = module_of(rel)
            decls: list[tuple[str, str, int]] = []
            for name, kind, end, inherits in raw_decls:
                decls.append((name, kind, end))
                self.by_name.setdefault(name, {}).setdefault(module, []).append((rel, end, kind))
                if kind == "class" and inherits:
                    self.parent.setdefault((module, name), inherits.rsplit(".", 1)[-1])
                    self.children.setdefault(inherits.rsplit(".", 1)[-1], set()).add((module, name))
            self.file_decls[rel] = decls

    def file_types(self, rel: str) -> list[tuple[int, int, str]]:
        """(body open, body close, name) of each type declared in REL."""
        if rel not in self._file_types:
            out = []
            for name, _, end in self.file_decls.get(rel, ()):
                span = body_at(self.text[rel], end)
                if span is not None:
                    out.append((span[0], span[1], name))
            self._file_types[rel] = out
        return self._file_types[rel]

    def enclosing(self, rel: str, offset: int) -> str:
        """The innermost type whose body in REL holds OFFSET."""
        best, width = "", None
        for start, end, name in self.file_types(rel):
            if start < offset < end and (width is None or end - start < width):
                best, width = name, end - start
        return best

    def resolve(self, name: str, module: str) -> tuple[str, str] | None:
        """The repo type NAME as MODULE sees it: its own declaration, else another module's. None for a type the
        repo only extends (AppKit's)."""
        modules = self.by_name.get(name)
        if not modules:
            return None
        declared = sorted(m for m, decls in modules.items() if any(kind != "extension" for _, _, kind in decls))
        if not declared:
            return None
        return (module if module in declared else declared[0], name)

    def spans(self, key: tuple[str, str]) -> list[tuple[str, int, int]]:
        """(file, body open, body close) of the type's declaration and its extensions in its module."""
        if key not in self._spans:
            out = []
            for rel, end, _ in self.by_name.get(key[1], {}).get(key[0], ()):
                span = body_at(self.text[rel], end)
                if span is not None:
                    out.append((rel, span[0], span[1]))
            self._spans[key] = out
        return self._spans[key]

    def chain(self, key: tuple[str, str]) -> tuple[list[tuple[str, str]], str]:
        """KEY and its superclasses declared in the repo, and the first superclass that is not (AppKit's)."""
        out: list[tuple[str, str]] = []
        current: tuple[str, str] | None = key
        while current is not None and current not in out and len(out) < 16:
            out.append(current)
            above = self.parent.get(current)
            if not above:
                return out, ""
            found = self.resolve(above, current[0])
            if found is None:
                return out, above
            current = found
        return out, ""

    def family(self, key: tuple[str, str]) -> list[tuple[str, str]]:
        """KEY, its superclasses and every class below it: where a function it calls by bare name can live."""
        out = list(self.chain(key)[0])
        queue = [key]
        seen = {key}
        while queue:
            current = queue.pop(0)
            for child in sorted(self.children.get(current[1], ())):
                if child not in seen and self.resolve(self.parent.get(child, ""), child[0]) == current:
                    seen.add(child)
                    out.append(child)
                    queue.append(child)
        return out

    def kind(self, name: str, module: str) -> str:
        """"view", "layer", "cell" or "" (not known) for a type name."""
        if APPKIT_VIEW.match(name):
            return "view"
        if APPKIT_CELL.match(name):
            return "cell"
        key = self.resolve(name, module)
        if key is not None:
            above = self.chain(key)[1]
            if APPKIT_VIEW.match(above):
                return "view"
            if APPKIT_CELL.match(above):
                return "cell"
            if LAYER.match(above):
                return "layer"
            return ""
        return "layer" if LAYER.match(name) else ""

    def functions(self, key: tuple[str, str], func: str) -> list[tuple[tuple[str, str], str, int, int]]:
        """(type, file, body open, body close) of each `func FUNC(` in KEY's family."""
        pattern = re.compile(r"\bfunc\s+" + re.escape(func) + r"\s*(?:<[^>\n]*>)?\s*\(")
        out = []
        for member in self.family(key):
            out.extend((member, *found) for found in self.bodies(member, pattern, braces_follow=False))
        return out

    def bodies(self, key: tuple[str, str], pattern: re.Pattern[str], braces_follow: bool) -> list[tuple[str, int, int]]:
        """(file, open, close) of the body of each PATTERN match declared directly in KEY. With BRACES_FOLLOW the
        body must open on the declaration's own line (a property's observers); (file, -1, -1) when it has none."""
        out = []
        for rel, start, end in self.spans(key):
            text = self.text[rel]
            for match in pattern.finditer(text, start, end):
                if self.enclosing(rel, match.start()) != key[1]:
                    continue
                at = match.end()
                if braces_follow:
                    if sum(1 if t.group() == "{" else -1 if t.group() == "}" else 0 for t in TOKEN.finditer(text, start, match.start())) != 1:
                        continue  # a local of one of the type's functions, not its property
                    line_end = text.find("\n", at)
                    at = text.find("{", at, line_end if line_end >= 0 else len(text))
                    if at < 0:
                        out.append((rel, -1, -1))
                        continue
                span = body_at(text, at)
                if span is not None and span[1] <= end:
                    out.append((rel, span[0], span[1]))
        return out

    def type_in(self, declaration: str, identifier: str, module: str) -> str:
        """The type a `let`/`var` line gives IDENTIFIER: its annotation, its initializer, or a factory's result."""
        after = declared_after(declaration, identifier)
        if after is None:
            return ""
        annotation = re.match(r"\s*:\s*(?:\[\s*)?([A-Z]\w*)", after)
        if annotation:
            return annotation.group(1)
        made = _MADE_RE.match(after)
        if not made:
            return ""
        if not made.group(2) or made.group(2) == "init":
            return made.group(1)
        owner = self.resolve(made.group(1), module)
        if owner is None:
            return ""
        result = _factory_fn_re(made.group(2))
        for rel, start, end in self.spans(owner):
            found = result.search(self.text[rel], start, end)
            if found:
                return found.group(1)
        return ""

    def declared(self, key: tuple[str, str], identifier: str, body: str) -> str:
        """The type of IDENTIFIER: a local of BODY first, else a property of KEY or of a superclass."""
        if identifier in body and ("let" in body or "var" in body):
            for local in _local_mention_re(identifier).finditer(body):
                if declared_after(local.group(0), identifier) is not None:
                    return self.type_in(local.group(0), identifier, key[0])
        if (key, identifier) not in self._declared:
            # A property's line starts with its modifiers; `guard let x = ...` in another function does not.
            pattern = _prop_decl_re(identifier)
            self._declared[(key, identifier)] = next(
                (found for member in self.chain(key)[0] for rel, start, end in self.spans(member)
                 for match in pattern.finditer(self.text[rel], start, end)
                 if not _GUARD_IF_RE.match(match.group(0))
                 for found in [self.type_in(match.group(0), identifier, member[0])] if found), "")
        return self._declared[(key, identifier)]

    def member_marks(self, key: tuple[str, str], name: str, call: bool) -> bool | None:
        """Whether property NAME's observers (or method NAME's body) of the repo type KEY write a view. None when
        neither KEY nor a superclass in the repo declares it: it is AppKit's."""
        memo = (key, name, call)
        if memo in self._marks:
            return self._marks[memo]
        if self._nesting >= NESTING:
            return None
        self._marks[memo] = False  # a cycle through this member adds nothing
        self._nesting += 1
        try:
            self._marks[memo] = self.member_writes(key, name, call)
        finally:
            self._nesting -= 1
        return self._marks[memo]

    def member_writes(self, key: tuple[str, str], name: str, call: bool) -> bool | None:
        pattern = _member_fn_re(name) if call else _member_var_re(name)
        result: bool | None = None
        for member in self.chain(key)[0]:
            for rel, start, end in self.bodies(member, pattern, braces_follow=not call):
                if start < 0:
                    result = bool(result)
                    continue
                kind = self.kind(member[1], member[0])
                result = bool(result) or bool(Reach(self, member, kind).writes(rel, start, end, 1))
            if result is not None:
                break
        return result


class Reach:
    """What one hook (or one member of a view) reaches: the lines that write a view."""

    def __init__(self, tree: Tree, key: tuple[str, str], kind: str) -> None:
        self.tree, self.key, self.kind = tree, key, kind
        self.seen_bodies: set[tuple[str, int]] = set()
        self.seen_calls: set[tuple[tuple[str, str], str]] = set()

    def writes(self, rel: str, start: int, end: int, depth: int) -> list[tuple[str, int, str]]:
        """(file, line, text) of each view write in the body REL[START:END] and the helpers it calls."""
        if (rel, start) in self.seen_bodies or depth > DEPTH:
            return []
        self.seen_bodies.add((rel, start))
        text = self.tree.text[rel]
        body = text[start:end + 1]
        for match in ESCAPING.finditer(body):
            brace = match.start("capture") if match.group("capture") else match.end() - 1
            span = body_at(body, brace)
            if span is not None:
                body = body[:span[0] + 1] + re.sub(r"[^\n]", " ", body[span[0] + 1:span[1]]) + body[span[1]:]
        out: list[tuple[str, int, str]] = []
        first = text.count("\n", 0, start) + 1
        raw_lines = text[start:end + 1].split("\n")
        for index, line in enumerate(body.split("\n")):
            raw = raw_lines[index]
            if ALLOW.search(raw):
                continue
            code = STRING.sub('""', TOKEN.sub(lambda m: "" if m.group().startswith("//") else m.group(), line))
            if not code.strip():
                continue
            if self.line_writes(code, body):
                out.append((rel, first + index, raw.strip()))
            for call in BARE_CALL.finditer(code):
                name = call.group("name")
                if name in NOT_CALLS or (self.key, name) in self.seen_calls:
                    continue
                self.seen_calls.add((self.key, name))
                for member, file, opened, closed in self.tree.functions(self.key, name):
                    helper = self if member == self.key else Reach(self.tree, member, self.tree.kind(member[1], member[0]) or self.kind)
                    helper.seen_bodies, helper.seen_calls = self.seen_bodies, self.seen_calls
                    out.extend(helper.writes(file, opened, closed, depth + 1))
        return out

    def receiver(self, receiver: str, body: str) -> tuple[str, tuple[str, str] | None]:
        """("view" | "layer" | "cell" | "self" | "", the repo type when the receiver is one) for a receiver."""
        parts = [re.sub(r"\[.*", "", part).strip("?!") for part in receiver.split(".") if part]
        if parts and parts[0] == "self":
            parts = parts[1:]
            if not parts:
                return "self", self.key
        if any(part in LAYER_PARTS or part.endswith("Layer") or part.endswith("Layers") for part in parts):
            return "layer", None
        if len(parts) != 1 or not re.match(r"[a-z_]", parts[0]):
            return "", None
        name = self.tree.declared(self.key, parts[0], body)
        if not name:
            return "", None
        return self.tree.kind(name, self.key[0]), self.tree.resolve(name, self.key[0])

    def property_writes(self, kind: str, owner: tuple[str, str] | None, name: str, bare: bool) -> bool:
        if owner is not None:
            marks = self.tree.member_marks(owner, name, call=False)
            if marks is not None:
                return marks
        if name in STRICT:
            return kind == "view" if bare else kind in ("view", "")
        return name in LOOSE and kind == "view"

    def line_writes(self, code: str, body: str) -> bool:
        if MARKS.search(code):
            return True
        own_kind = self.tree.kind(self.key[1], self.key[0]) or self.kind
        for match in MEMBER_WRITE.finditer(code):
            kind, owner = self.receiver(match.group("recv"), body)
            if kind == "layer":
                continue
            if kind == "self":
                kind, bare = own_kind, True
            else:
                bare = False
            if self.property_writes(kind, owner, match.group("name"), bare):
                return True
        for match in BARE_WRITE.finditer(code):
            name = match.group("name")
            if name in body and _local_decl_re(name).search(body):
                continue  # a local of this body, not the view's property
            if self.property_writes(own_kind, self.key, name, True):
                return True
        for match in MEMBER_CALL.finditer(code):
            kind, owner = self.receiver(match.group("recv"), body)
            name = match.group("name")
            if kind in ("layer", "self"):
                continue
            if name == "setNeedsDisplay":
                if match.group("arg") and kind == "view":
                    return True
            elif kind == "view" and owner is not None and self.tree.member_marks(owner, name, call=True):
                return True
        for match in BARE_CALL.finditer(code):
            if match.group("name") == "setNeedsDisplay" and match.group("arg") and own_kind == "view":
                return True
        return False


_SCAN_TREE: Tree | None = None


def _scan_rels_chunk(rels: list[str]) -> list[tuple[str, int, str, str]]:
    tree = _SCAN_TREE
    assert tree is not None
    out: list[tuple[str, int, str, str]] = []
    for rel in rels:
        text = tree.text[rel]
        for (kind, label, pattern), (guard_a, guard_b) in zip(HOOKS, _HOOK_GUARDS):
            if guard_a not in text or guard_b not in text:
                continue
            for match in pattern.finditer(text):
                # A line comment that quotes a declaration is not one.
                if "//" in text[text.rfind("\n", 0, match.start()) + 1:match.start()]:
                    continue
                span = body_at(text, match.end())
                name = tree.enclosing(rel, match.start())
                if span is None or not name:
                    continue
                key = (module_of(rel), name)
                hook_name = f"{name}.{label}"
                for file, line, raw in Reach(tree, key, kind).writes(rel, span[0], span[1], 1):
                    out.append((file, line, hook_name, raw))
    return out


def scan(root: str) -> dict[str, list[tuple[int, str, str]]]:
    """{file: [(line, hook, text)]}, each line once, under the first hook that reaches it."""
    global _SCAN_TREE
    tree = Tree(root)
    trigger_rels = sorted(tree._trigger_rels)
    hits: dict[str, dict[int, tuple[str, str]]] = {}
    if not trigger_rels:
        return {}
    workers = min(os.cpu_count() or 1, 8)
    prev_tree = _SCAN_TREE
    _SCAN_TREE = tree
    try:
        if (
            len(trigger_rels) >= 32
            and workers >= 2
            and getattr(sys.modules.get(__name__), "_scan_rels_chunk", None) is _scan_rels_chunk
            and threading.active_count() == 1
        ):
            batch = max(8, (len(trigger_rels) + workers * 4 - 1) // (workers * 4))
            chunks = [trigger_rels[i:i + batch] for i in range(0, len(trigger_rels), batch)]
            with _managed_fork_pool(workers) as pool:
                if pool is not None:
                    parts = pool.map(_scan_rels_chunk, chunks)
                else:
                    parts = [_scan_rels_chunk(trigger_rels)]
        else:
            parts = [_scan_rels_chunk(trigger_rels)]
    finally:
        _SCAN_TREE = prev_tree
    for part in parts:
        for file, line, hook_name, raw in part:
            hits.setdefault(file, {}).setdefault(line, (hook_name, raw))
    return {rel: [(line, *found[line]) for line in sorted(found)] for rel, found in sorted(hits.items())}


def read_baseline(root: str) -> dict[str, tuple[int, str]]:
    rows: dict[str, tuple[int, str]] = {}
    path = os.path.join(root, BASELINE)
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3 or not parts[1].isdigit() or not parts[2]:
                print(f"check-display-writes: bad baseline row: {line!r}", file=sys.stderr)
                sys.exit(2)
            rows[parts[0]] = (int(parts[1]), parts[2])
    return rows


HEADER = ("# path\tmatching lines\twhy the view write stays for now (check-display-writes.py; the count only goes "
          "down, to zero: write the view where its state changes and lower its row)\n")


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    root = os.path.abspath(args[0]) if args else os.getcwd()
    hits = scan(root)
    if "--list" in argv:
        for rel, found in hits.items():
            for line, hook, raw in found:
                print(f"{rel}:{line}: {hook}: {raw}")
        return 0
    baseline = read_baseline(root)
    if "--write-baseline" in argv:
        with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as handle:
            handle.write(HEADER)
            for rel, found in hits.items():
                handle.write(f"{rel}\t{len(found)}\t{baseline.get(rel, (0, DEFAULT_WHY))[1]}\n")
        print(f"check-display-writes: wrote {len(hits)} row(s), {sum(len(v) for v in hits.values())} line(s)")
        return 0
    status = 0
    for rel, found in hits.items():
        allowed = baseline.get(rel, (0, ""))[0]
        if len(found) > allowed:
            status = 1
            print(
                f"check-display-writes: {rel} has {len(found)} view write(s) in a display hook, baseline {allowed}. "
                "updateLayer(), viewWillDraw(), draw and a layer's display or layout run while Core Animation "
                "displays the layers: a view marked there (a tint, a label's color, isHidden, needsDisplay, "
                "needsLayout, addSubview) makes AppKit display the window a second time in the same commit and walk "
                "every layer of the app. Write the view where its state changes (its setter, configure, layout(), "
                "viewDidChangeEffectiveAppearance) and keep the hook to its own layers. A line that is not a view "
                "write says why: // display-write-allow: <reason>.",
                file=sys.stderr,
            )
            for line, hook, raw in found:
                print(f"  {rel}:{line}: {hook}: {raw}", file=sys.stderr)
    for rel, (allowed, _) in sorted(baseline.items()):
        count = len(hits.get(rel, []))
        if count < allowed:
            print(
                f"check-display-writes: {rel} now has {count} view write(s) in a display hook, baseline {allowed}. "
                f"Lower its row in {BASELINE} to {count}" + (" (delete the row)" if count == 0 else "") + ".",
                file=sys.stderr,
            )
    if status == 0:
        print(f"check-display-writes: ok ({sum(len(v) for v in hits.values())} baselined line(s) in {len(hits)} file(s))")
    return status


def guarded_main(argv: list[str]) -> int:
    """`main`, failing open on a bug in the guard (not on a finding)."""
    try:
        return main(argv)
    except SystemExit:
        raise
    except Exception as error:  # noqa: BLE001 - fail open on any guard bug
        print(f"check-display-writes: WARNING: the guard failed ({type(error).__name__}: {error}); not applied. "
              "Tell the owner of the display-pass audit with this line.", file=sys.stderr)
        return 0


if __name__ == "__main__":
    sys.exit(guarded_main(sys.argv[1:]))
