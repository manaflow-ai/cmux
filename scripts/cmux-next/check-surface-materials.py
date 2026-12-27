#!/usr/bin/env python3
"""Fails when a cmux NEXT surface shows a material its kind does not allow.

    check-surface-materials.py [ROOT]

Leo, 2026-11-09: "we need to be auditing all of the app, like what is supposed to be native-looking,
what is supposed to be not as native ... it's just a consistency, okay?" The rule is
design/surface-materials.md; the kinds and every native glass file's kind are in
schemas/surface-materials/surface-materials.json.

Rules:
  native-unlisted  a Swift file under Packages/macOS/CmuxNext/Sources builds glass (Glass.make*,
                   GlassPanelView, NSGlassEffectView, NSVisualEffectView, .glassEffect,
                   CardSurfaceView, FindPillView) and the manifest gives it no kind. A new floating
                   surface is web (web-floating): give a native one a kind only with a reason in the PR.
  native-kind      a native file's kind is not a kind, or is a web kind (web-floating, web-content).
  native-material  a native file's material is not one its kind allows: a sidebar card that builds
                   real glass instead of the card veil, a surface that builds both, a kind
                   that allows no glass.
  native-stale     a manifest entry whose file is gone or no longer builds glass.
  web-floating     a floating web surface in the agent pane's code (webviews/src/ui, webviews/src/agent-session):
                   a JSX element whose own className carries both `ui-popup` and `ui-glass` (a string, a
                   multiline cx(...)) and no `data-host-glass=` attribute of its own. In a see-through
                   Chromium pane it reads as a flat box beside the menus on the App's glass. A
                   `host-glass-allow: <reason>` comment inside that opening tag passes; so does a file in
                   web_floating_pending, the backlog, which fails as stale once the file has no unmarked surface.
"""
from __future__ import annotations

import json
import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

MANIFEST = "schemas/surface-materials/surface-materials.json"
NATIVE_ROOT = "Packages/macOS/CmuxNext/Sources"
WEB_ROOT = "webviews/src"
WEB_SCOPES = ("ui/", "agent-session/")
WEB_KINDS = {"web-floating", "web-content"}

REAL_GLASS = re.compile(
    r"Glass\.make(?:Surface|OverlayPanel|MenuPanel|Panel)\(|GlassPanelView\(|NSGlassEffectView\(|"
    r"NSVisualEffectView\(|\.glassEffect\(|FindPillView\(|OverlaySurfaceView\("
)
CARD_VEIL = re.compile(r"CardSurfaceView\(")
POPUP = re.compile(r"(?<![\w-])ui-popup(?![\w-])")
GLASS = re.compile(r"(?<![\w-])ui-glass(?![\w-])")
HOST_GLASS = re.compile(r"(?<![\w-])data-host-glass=")
TAG_START = re.compile(r"<[A-Za-z][\w.]*")
SKIP_WEB = re.compile(r"(\.gallery\.|\.test\.|/prototypes/|/test/)")


def code_lines(text: str) -> list[str]:
    """The file's lines with whole-line comments blanked, so a comment naming a view does not count."""
    out = []
    for line in text.splitlines():
        stripped = line.lstrip()
        out.append("" if stripped.startswith("//") or stripped.startswith("*") else line)
    return out


def opening_tags(text: str):
    """Each JSX opening tag: (offset, its whole text, its own attributes, its own comments). Its own attributes are
    the tag's text outside braces with string contents blanked, so a mark nested in a value (a child element, a
    string) is not the element's; its own comments are the comments outside braces."""
    for match in TAG_START.finditer(text):
        depth = 0
        quote = ""
        own: list[str] = []
        notes: list[str] = []
        index = match.end()
        while index < len(text):
            char = text[index]
            if not quote and text.startswith(("//", "/*"), index):
                block = text.startswith("/*", index)
                end = text.find("*/" if block else "\n", index + 2)
                end = len(text) if end < 0 else end + (2 if block else 0)
                if depth == 0:
                    notes.append(text[index:end])
                index = end
                continue
            if quote:
                if char == "\\":
                    index += 1
                elif char == quote:
                    quote = ""
                    if depth == 0:
                        own.append(char)
            elif char in "\"'`":
                quote = char
                if depth == 0:
                    own.append(char)
            elif char == "{":
                depth += 1
            elif char == "}":
                depth -= 1
            elif char == ">" and depth == 0:
                yield match.start(), text[match.start() : index + 1], "".join(own), "\n".join(notes)
                break
            elif char == "<" and depth == 0:
                break  # a comparison or a stray `<`, not a tag
            elif depth == 0:
                own.append(char)
            index += 1


# A class held in a const: a string or a cx(...) of strings, never a component or a function.
CONST = re.compile(r"\bconst\s+(\w+)\s*=([^;]*);", re.S)
# `className=`, with the whitespace JSX allows around the `=`.
CLASS_NAME = re.compile(r"className\s*=\s*")


def class_attribute(tag: str) -> str:
    """The value of the tag's own `className` (outside braces), or "" without one."""
    depth = 0
    quote = ""
    index = 0
    while index < len(tag):
        char = tag[index]
        if not quote and tag.startswith(("//", "/*"), index):
            block = tag.startswith("/*", index)
            end = tag.find("*/" if block else "\n", index + 2)
            index = len(tag) if end < 0 else end + (2 if block else 0)
            continue
        if quote:
            if char == "\\":
                index += 1
            elif char == quote:
                quote = ""
        elif char in "\"'`":
            quote = char
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
        elif depth == 0 and tag[index - 1 : index].isspace() and (attribute := CLASS_NAME.match(tag, index)):
            return balanced_value(tag, attribute.end())
        index += 1
    return ""


def balanced_value(tag: str, start: int) -> str:
    """The attribute value at `start`: a quoted string to its quote, or `{...}` to its balancing brace."""
    opener = tag[start : start + 1]
    if opener in ("\"", "'"):
        end = tag.find(opener, start + 1)
        return tag[start : (len(tag) if end < 0 else end + 1)]
    if opener != "{":
        return ""
    depth = 0
    quote = ""
    index = start
    while index < len(tag):
        char = tag[index]
        if not quote and tag.startswith(("//", "/*"), index):
            block = tag.startswith("/*", index)
            end = tag.find("*/" if block else "\n", index + 2)
            index = len(tag) if end < 0 else end + (2 if block else 0)
            continue
        if quote:
            if char == "\\":
                index += 1
            elif char == quote:
                quote = ""
        elif char in "\"'`":
            quote = char
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return tag[start : index + 1]
        index += 1
    return tag[start:]


def strings_and_code(value: str) -> tuple[str, str]:
    """A className value split into the text of its string literals (the classes) and the code around them (where a
    const is named), with comments in neither. A template literal's text is a string; its `${...}` is code."""
    strings: list[str] = []
    code: list[str] = []
    index = 0
    while index < len(value):
        char = value[index]
        if value.startswith(("//", "/*"), index):
            block = value.startswith("/*", index)
            end = value.find("*/" if block else "\n", index + 2)
            index = len(value) if end < 0 else end + (2 if block else 0)
            code.append(" ")
            continue
        if char in "\"'`":
            index += 1
            while index < len(value) and value[index] != char:
                if value[index] == "\\":
                    index += 1
                elif char == "`" and value.startswith("${", index):
                    inner = balanced_value(value, index + 1)
                    inner_strings, inner_code = strings_and_code(inner[1:-1])
                    strings.append(" " + inner_strings + " ")
                    code.append(" " + inner_code + " ")
                    index += 1 + len(inner)
                    continue
                else:
                    strings.append(value[index])
                index += 1
            strings.append(" ")
            code.append(' "" ')
            index += 1
            continue
        code.append(char)
        index += 1
    return "".join(strings), "".join(code)


def unmarked_surfaces(text: str) -> list[int]:
    """The 1-based lines of the floating glass elements with no host glass of their own and no allowance. A class
    held in a const of the same file (`const popupClassName = cx("ui-popup ui-glass ...")`) counts as the tag's when
    the tag's className names it."""
    # Neither a direct className nor a local const can match both POPUP and GLASS unless both tokens appear in text.
    if "ui-popup" not in text or "ui-glass" not in text:
        return []
    floating_names = [
        m.group(1)
        for m in CONST.finditer(text)
        if POPUP.search(m.group(2)) and GLASS.search(m.group(2)) and "<" not in m.group(2) and "=>" not in m.group(2)
    ]
    lines = []
    for offset, tag, own, notes in opening_tags(text):
        # The element's own className, whole: a string, or a braced expression to its balancing brace.
        classes = class_attribute(tag)
        # Its classes are the text of its string literals; a const is named only in its code, a braced expression.
        strings, code = strings_and_code(classes)
        code = code if classes.startswith("{") else ""
        named = any(re.search(r"\b" + name + r"\b", code) for name in floating_names)
        floating = (POPUP.search(strings) and GLASS.search(strings)) or named
        if floating and not HOST_GLASS.search(own) and "host-glass-allow:" not in notes:
            lines.append(text.count("\n", 0, offset) + 1)
    return lines


def native_materials(text: str) -> set[str]:
    # Blanked comment lines can only remove single-line matches, never create one: skip line splitting for files
    # that do not contain any glass or card-veil constructor token.
    has_real = REAL_GLASS.search(text) is not None
    has_veil = "CardSurfaceView(" in text
    if not has_real and not has_veil:
        return set()
    body = "\n".join(code_lines(text))
    found = set()
    if has_real and REAL_GLASS.search(body):
        found.add("real-glass")
    if has_veil and CARD_VEIL.search(body):
        found.add("card-veil")
    return found


_SM_SWIFT_PATHS: list[tuple[str, str]] | None = None


def _scan_native_materials_slice(args: tuple[int, int]) -> list[tuple[int, str, set[str]]]:
    assert _SM_SWIFT_PATHS is not None
    start, stride = args
    swift_paths = _SM_SWIFT_PATHS
    out: list[tuple[int, str, set[str]]] = []
    for pos in range(start, len(swift_paths), stride):
        rel, full = swift_paths[pos]
        with open(full, "rb") as fh:
            raw = fh.read()
        if (b"Glass" not in raw and b".glassEffect(" not in raw and b"CardSurfaceView(" not in raw
                and b"NSVisualEffectView(" not in raw and b"FindPillView(" not in raw
                and b"OverlaySurfaceView(" not in raw):
            continue
        materials = native_materials(raw.decode("utf-8", errors="replace"))
        if materials:
            out.append((pos, rel, materials))
    return out


def check(root: Path) -> list[str]:
    errors: list[str] = []
    manifest_path = root / MANIFEST
    try:
        manifest = json.loads(manifest_path.read_text())
    except (OSError, ValueError) as error:
        return [f"{MANIFEST}: unreadable ({error})"]
    kinds: dict = manifest.get("kinds", {})
    native: dict = manifest.get("native", {})
    pending: dict = manifest.get("web_floating_pending", {})

    sources = root / NATIVE_ROOT
    seen: dict[str, set[str]] = {}
    if sources.is_dir():
        sources_str = str(sources)
        swift_paths: list[tuple[str, str]] = []
        stack = [(sources_str, "")]
        while stack:
            cur, rel_prefix = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        fname = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                stack.append((entry.path, f"{rel_prefix}{fname}/"))
                            elif fname.endswith(".swift"):
                                swift_paths.append((f"{rel_prefix}{fname}", entry.path))
                        except OSError:
                            pass
            except OSError:
                pass
        swift_paths.sort()
        global _SM_SWIFT_PATHS
        prev_paths = _SM_SWIFT_PATHS
        _SM_SWIFT_PATHS = swift_paths
        try:
            workers = min(os.cpu_count() or 1, 8)
            if (
                len(swift_paths) >= 256
                and workers >= 2
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_scan_native_materials_slice", None) is _scan_native_materials_slice
            ):
                slices = [(w, workers) for w in range(workers)]
                try:
                    ctx = multiprocessing.get_context("fork")
                    with ctx.Pool(processes=workers) as pool:
                        parts = pool.map(_scan_native_materials_slice, slices)
                        pool.close()
                        pool.join()
                except (OSError, ValueError):
                    parts = [_scan_native_materials_slice((0, 1))]
            else:
                parts = [_scan_native_materials_slice((0, 1))]
        finally:
            _SM_SWIFT_PATHS = prev_paths
        ordered = [entry for part in parts for entry in part]
        ordered.sort(key=lambda entry: entry[0])
        for _, rel, materials in ordered:
            seen[rel] = materials

    for rel, materials in seen.items():
        kind = native.get(rel)
        if kind is None:
            errors.append(
                f"{NATIVE_ROOT}/{rel}: [native-unlisted] builds {', '.join(sorted(materials))} with no kind in {MANIFEST}."
                " A new floating surface is web (web-floating, shared web); a native one needs a kind and a reason"
                " (design/surface-materials.md)."
            )
            continue
        spec = kinds.get(kind)
        if spec is None or kind in WEB_KINDS:
            errors.append(f"{NATIVE_ROOT}/{rel}: [native-kind] kind '{kind}' is not a native kind")
            continue
        allowed = set(spec.get("materials", []))
        wrong = materials - allowed
        if wrong:
            errors.append(
                f"{NATIVE_ROOT}/{rel}: [native-material] a {kind} surface shows {', '.join(sorted(wrong))};"
                f" its kind allows {', '.join(sorted(allowed))} (design/surface-materials.md)"
            )
    for rel in sorted(set(native) - set(seen)):
        errors.append(f"{MANIFEST}: [native-stale] {rel} is gone or builds no glass: remove its entry")

    web = root / WEB_ROOT
    unmarked: set[str] = set()
    if web.is_dir():
        web_str = str(web)
        web_paths: list[tuple[str, str]] = []
        for scope in WEB_SCOPES:
            scope_clean = scope.rstrip("/")
            scope_root = os.path.join(web_str, scope_clean)
            if not os.path.isdir(scope_root):
                continue
            stack = [(scope_root, f"{scope_clean}/")]
            while stack:
                cur, rel_prefix = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            fname = entry.name
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    if fname not in ("prototypes", "test"):
                                        stack.append((entry.path, f"{rel_prefix}{fname}/"))
                                    continue
                            except OSError:
                                continue
                            if not fname.endswith(".tsx") or ".gallery." in fname or ".test." in fname:
                                continue
                            rel = f"{rel_prefix}{fname}"
                            if SKIP_WEB.search("/" + rel):
                                continue
                            web_paths.append((rel, entry.path))
                except OSError:
                    pass
        web_paths.sort()
        for rel, full in web_paths:
            with open(full, "rb") as fh:
                raw = fh.read()
            if b"ui-popup" not in raw or b"ui-glass" not in raw:
                continue
            text = raw.decode("utf-8", errors="replace")
            for line in unmarked_surfaces(text):
                unmarked.add(rel)
                if rel not in pending:
                    errors.append(
                        f"{WEB_ROOT}/{rel}:{line}: [web-floating] a floating ui-glass surface without data-host-glass:"
                        " in the agent pane it reads flat beside menus on the App's glass. Mark it"
                        ' data-host-glass="menu|popover|chip" (ui/glass/hostGlass.ts) or say why: host-glass-allow: <reason>'
                    )
    for rel in sorted(set(pending) - unmarked):
        errors.append(f"{MANIFEST}: [web-floating] {rel} is marked or gone now: remove it from web_floating_pending")
    return errors


def main() -> int:
    root = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    errors = check(root)
    for error in errors:
        print(error)
    if errors:
        print(f"check-surface-materials: {len(errors)} finding(s). Rule: design/surface-materials.md")
        return 1
    print("check-surface-materials: every surface shows a material its kind allows")
    return 0


if __name__ == "__main__":
    sys.exit(main())
