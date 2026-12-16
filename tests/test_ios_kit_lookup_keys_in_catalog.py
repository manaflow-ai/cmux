#!/usr/bin/env python3
"""Every key a CmuxMobileKit module looks up in its own catalog is in that catalog, in all nine languages.

`Text("\\(n) of \\(total)", bundle: .module)` names the right bundle, but when the catalog has no
"%lld of %lld" entry the lookup falls back to the key itself: English on every phone (2026-12-16: the agent
chat's question pager "1 of 2", "Turn %lld of %lld" and a file row's "additions" label read English on a
German phone though they passed `bundle: .module`). `tests/test_ios_kit_lookups_use_module_catalog.py`
checks that a lookup names its bundle; this checks that the bundle can answer it.

A key matches an entry when they are equal after every Swift interpolation `\\(…)` and every format
specifier (`%@`, `%lld`, `%1$@`, `%.1f`, `%#@files@`, …) is replaced by one token, so the check does not
depend on which specifier Xcode would extract for an interpolated type. A key with no letters ("",
"\\(a) · \\(b)", "+\\(n)") has nothing to translate and is not checked.

An entry Xcode marks `stale` still counts: manual keys (keyed lookups with a default value, keys built from
interpolation) often show as stale in the editor while the code uses them. It still needs all nine
languages. An entry marked `shouldTranslate: false` needs none.

Not checked: files compiled only in DEBUG (`#if DEBUG` before any code) and screenshot galleries, demo and
mock scripts and list stress rigs, which no person reads in a release build.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "cmux-next-ios" / "CmuxMobileKit" / "Sources"
LANGUAGES = ("ar", "de", "en", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant")
SKIPPED_NAMES = re.compile(r"Gallery|Demo|Mock|^ListStress")

# A lookup that starts with a string literal: `Text("…"`, `String(localized: "…"`.
START = re.compile(r'(?<![A-Za-z.])(Text|String)\((localized: )?"')
SPECIFIER = re.compile(r"%(?:#@[A-Za-z0-9_]+@|(?:\d+\$)?[-+ #0']*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfFeEgGcCsSpaA])")
TOKEN = "\u0000"

# Known misses when this check landed (2026-12-16), to translate and remove: 91 lookups in Chief,
# Settings and Workspaces, each (path under Sources, key as reported). A new miss fails; so does an entry
# here that no longer misses, so the list only shrinks.
TODO_MISSING: set[tuple[str, str]] = set()


def read_literal(text: str, start: int) -> tuple[str, int] | None:
    """The Swift string literal whose opening quote is at `start`: its key text (each `\\(…)` as TOKEN)
    and the index after its closing quote. None for a multi-line or raw literal."""
    if text.startswith('"""', start):
        return None
    out: list[str] = []
    i = start + 1
    while i < len(text):
        c = text[i]
        if c == '"':
            return "".join(out), i + 1
        if c == "\n":
            return None
        if c == "\\":
            nxt = text[i + 1] if i + 1 < len(text) else ""
            if nxt == "(":
                end = skip_parens(text, i + 1)
                if end is None:
                    return None
                out.append(TOKEN)
                i = end
                continue
            if nxt == "u" and text.startswith("{", i + 2):
                close = text.find("}", i + 3)
                if close == -1:
                    return None
                out.append(chr(int(text[i + 3 : close], 16)))
                i = close + 1
                continue
            out.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\", "0": "\0"}.get(nxt, nxt))
            i += 2
            continue
        out.append(c)
        i += 1
    return None


def skip_parens(text: str, open_index: int) -> int | None:
    """The index after the `)` that closes the `(` at `open_index`, stepping over nested string literals."""
    depth = 0
    i = open_index
    while i < len(text):
        c = text[i]
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        elif c == '"':
            literal = read_literal(text, i)
            if literal is None:
                return None
            i = literal[1]
            continue
        elif c == "\n" and depth == 0:
            return None
        i += 1
    return None


def lookups(text: str) -> list[tuple[str, int]]:
    """(key, offset) for each `Text("…", bundle: .module)` and `String(localized: "…", … bundle: .module)`."""
    found: list[tuple[str, int]] = []
    for match in START.finditer(text):
        kind, localized = match.group(1), match.group(2)
        if kind == "String" and not localized:
            continue
        quote = match.end() - 1
        literal = read_literal(text, quote)
        if literal is None:
            continue
        key, after = literal
        call_end = skip_parens(text, match.start() + len(kind))
        if call_end is None:
            continue
        rest = text[after:call_end]
        if "bundle: .module" not in rest:
            continue
        found.append((key, match.start()))
    return found


def normalize(key: str) -> str:
    """One token for every interpolation and format specifier; `%%` is a literal percent."""
    return SPECIFIER.sub(TOKEN, key.replace("%%", "\u0001")).replace("\u0001", "%")


def source_key(key: str) -> str:
    """A key read from Swift source, normalized. In an interpolated literal a `%` is escaped to `%%` in the
    runtime key (SwiftUI and `String.LocalizationValue` escape literal segments), so it is never read as a
    specifier; a plain literal (`"Invite to %@"`, for `String(format:)`) is the key as written."""
    return normalize(key.replace("%", "%%") if TOKEN in key else key)


def debug_only(text: str) -> bool:
    """A file compiled only in DEBUG builds: `#if DEBUG` before any code."""
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        return stripped.startswith("#if DEBUG")
    return False


def entry_ok(entry: dict) -> bool:
    if entry.get("shouldTranslate") is False:
        return True
    localizations = entry.get("localizations", {})
    return all(language in localizations for language in LANGUAGES)


def catalog_index(path: Path) -> dict[str, list[dict]]:
    strings = json.loads(path.read_text(encoding="utf-8"))["strings"]
    index: dict[str, list[dict]] = {}
    for key, entry in strings.items():
        index.setdefault(normalize(key), []).append(entry)
    return index


def findings(sources: Path) -> list[str]:
    out: list[str] = []
    seen_todo: set[tuple[str, str]] = set()
    for module in sorted(p for p in sources.iterdir() if p.is_dir()):
        catalogs = sorted(module.rglob("*.xcstrings"))
        if not catalogs:
            continue
        index: dict[str, list[dict]] = {}
        for catalog in catalogs:
            for key, entries in catalog_index(catalog).items():
                index.setdefault(key, []).extend(entries)
        for path in sorted(module.rglob("*.swift")):
            if SKIPPED_NAMES.search(path.stem):
                continue
            text = path.read_text(encoding="utf-8")
            if debug_only(text):
                continue
            for key, offset in lookups(text):
                if not any(c.isalpha() for c in key.replace(TOKEN, "")):
                    continue  # nothing to translate: "", "\(a) · \(b)", "+\(n)"
                entries = index.get(source_key(key))
                shown = key.replace(TOKEN, "\\(…)")
                line = text[:offset].count("\n") + 1
                todo = (str(path.relative_to(sources)), shown)
                if todo in TODO_MISSING and not (entries and any(entry_ok(entry) for entry in entries)):
                    seen_todo.add(todo)
                    continue
                if not entries:
                    out.append(f"{path.relative_to(ROOT)}:{line}: no catalog entry for {shown!r}")
                elif not any(entry_ok(entry) for entry in entries):
                    out.append(f"{path.relative_to(ROOT)}:{line}: {shown!r} is not in all nine languages")
    if sources == SOURCES:
        for path, shown in sorted(TODO_MISSING - seen_todo):
            out.append(f"{path}: {shown!r} is in TODO_MISSING but no longer misses; remove it from the list")
    return out


def test_patterns() -> None:
    keys = lambda text: [key.replace(TOKEN, "*") for key, _ in lookups(text)]
    assert keys('Text("Done", bundle: .module)') == ["Done"]
    assert keys('Text("\\(n) of \\(total)", bundle: .module)') == ["* of *"]
    assert keys('Text("\\(f(a, ")")) files", bundle: .module)') == ["* files"]
    assert keys('String(localized: "Close", bundle: .module)') == ["Close"]
    assert keys('String(localized: "mobile.x", defaultValue: "X \\(y)", bundle: .module)') == ["mobile.x"]
    assert keys('Text("Done")') == []
    assert keys('Text(verbatim: "Done")') == []
    assert keys('String(describing: x)') == []
    assert keys('Text("a \\"quoted\\" word", bundle: .module)') == ['a "quoted" word']
    assert keys('Text("Done", bundle: .module) + Text("x")') == ["Done"]
    assert keys('Text("\\u{201C}\\(name)\\u{201D}", bundle: .module)') == ["\u201c*\u201d"]
    assert normalize("%lld of %lld") == normalize("\u0000 of \u0000")
    assert normalize("%1$@ · %2$@") == normalize("%@ · %@")
    assert normalize("%.1f s") == normalize("%lf s")
    assert normalize("%#@files@ changed") == normalize("%lld changed")
    assert normalize("100%%") == "100%"
    assert normalize("%lld%% used") == source_key("\u0000% used")
    assert source_key("Invite to %@") == normalize("Invite to %@")
    assert debug_only("// x\n#if DEBUG\nText(\"a\", bundle: .module)")
    full = {"localizations": {language: {} for language in LANGUAGES}}
    assert entry_ok(full)
    assert not entry_ok({"localizations": {"en": {}}})
    assert entry_ok({"shouldTranslate": False})


def main() -> int:
    test_patterns()
    found = findings(SOURCES)
    if found:
        print("FAIL: lookups whose key the module's catalog can't answer in all nine languages:")
        for line in found:
            print(f"  {line}")
        return 1
    print("PASS: every key a CmuxMobileKit module looks up is in its catalog, in all nine languages")
    return 0


if __name__ == "__main__":
    sys.exit(main())
