#!/usr/bin/env python3
# guard-inputs: Packages/**/*.swift cmux-next-ios/**/*.swift
"""Finds a Swift type declared twice in one module: the compile break two pull requests make when
each adds the same type in its own file and both merge (2026-12-05: #75012 and #74898 each added
`MobileHostSupervisor.SessionExposureError`, five minutes apart; the nightly a53b5c9 did not
compile, "invalid redeclaration", until #75227). One read of the sources, seconds, no compiler.

A module is every `.swift` file git tracks under one `Sources/<Target>/` folder of cmux-next
(`Packages/`, `cmux-next-ios/`). A declaration is
a `class`, `struct`, `enum`, `actor`, `protocol` or `typealias` at file scope or nested in a type
or an extension, keyed by its scope (`extension A.B` and `struct B` nested in `A` are one scope),
the `where` clause of the extension it is in, and the `#if` branches around it. Two with the same
key in one module are a redeclaration. Left out, as Swift allows them twice: a `private` or
`fileprivate` declaration (its file is its scope) and a type local to a function or closure.

Usage: check-swift-duplicate-types.py [--root DIR] [FILE ...]
  With FILEs (tests), they are one module. Exit 1 with each duplicate's places.
"""

from __future__ import annotations

import argparse
from bisect import bisect_right
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path



_STRIP_TOK = re.compile(r'//|/\*|#*"')
_BLOCK_COMMENT_TOK = re.compile(r"/\*|\*/")
_PLAIN_STR_TOK = re.compile(r'["\\\n]')
_NON_NL = re.compile(r"[^\n]+")


def _blank(text: str) -> str:
    if "\n" not in text:
        return " " * len(text)
    return _NON_NL.sub(lambda m: " " * len(m.group(0)), text)


def strip(source: str) -> str:
    """`source` with comments and string literals blanked (newlines kept), so braces and words
    in them are not read as code. Interpolated code inside a string is blanked too."""
    if "//" not in source and "/*" not in source and '"' not in source:
        return source
    out: list[str] = []
    last = 0
    i, n = 0, len(source)
    while i < n:
        match = _STRIP_TOK.search(source, i)
        if match is None:
            break
        pos = match.start()
        tok = match.group(0)
        if pos > last:
            out.append(source[last:pos])
        if tok == "//":
            j = source.find("\n", pos + 2)
            j = n if j < 0 else j
            out.append(" " * (j - pos))
            last = i = j
        elif tok == "/*":
            depth, j = 1, pos + 2
            while depth:
                bm = _BLOCK_COMMENT_TOK.search(source, j)
                if bm is None:
                    j = n
                    break
                depth += 1 if bm.group(0) == "/*" else -1
                j = bm.end()
            out.append(_blank(source[pos:j]))
            last = i = j
        else:
            hashes = len(tok) - 1
            start = pos
            i = pos + hashes
            multi = source.startswith('"""', i)
            quote = '"""' if multi else '"'
            i += len(quote)
            close = quote + "#" * hashes
            escape = "\\" + "#" * hashes
            if hashes == 0 and not multi:
                while i < n:
                    sm = _PLAIN_STR_TOK.search(source, i)
                    if sm is None:
                        i = n
                        break
                    ch = sm.group(0)
                    if ch == '"':
                        i = sm.end()
                        break
                    if ch == "\n":
                        i = sm.start()
                        break
                    if source.startswith("(", sm.end()):
                        i = sm.end() + 1
                        depth = 1
                        while i < n and depth:
                            if source[i] == '"':
                                k = i + 1
                                while k < n and source[k] != '"':
                                    k += 2 if source[k] == "\\" else 1
                                i = k + 1
                                continue
                            depth += {"(": 1, ")": -1}.get(source[i], 0)
                            i += 1
                    else:
                        i = sm.end() + 1
            else:
                esc_interp = escape + "("
                esc_len = len(escape)
                close_len = len(close)
                while i < n:
                    if source.startswith(esc_interp, i):
                        # Interpolation: skip to its closing parenthesis, strings inside included.
                        i += esc_len + 1
                        depth = 1
                        while i < n and depth:
                            if source[i] == '"':
                                k = i + 1
                                while k < n and source[k] != '"':
                                    k += 2 if source[k] == "\\" else 1
                                i = k + 1
                                continue
                            depth += {"(": 1, ")": -1}.get(source[i], 0)
                            i += 1
                    elif source.startswith(escape, i):
                        i += esc_len + 1
                    elif source.startswith(close, i):
                        i += close_len
                        break
                    elif not multi and source[i] == "\n":
                        break
                    else:
                        i += 1
            out.append(_blank(source[start:i]))
            last = i
    if last == 0:
        return source
    if last < n:
        out.append(source[last:])
    return "".join(out)


# cmux-next's Swift: its packages and its iPhone app (the guard-inputs above).
ROOTS = ("Packages/*.swift", "cmux-next-ios/*.swift")

HEADER = re.compile(
    r"(?:@[\w.]+(?:\([^()]*\))?\s+)*((?:[a-z]+(?:\([a-z]+\))?\s+)*)"
    r"\b(extension|class|struct|enum|actor|protocol|typealias)\s+([A-Za-z_][\w.]*)"
)


def _opens_here(pending: str, header: re.Match) -> bool:
    """Whether the brace after `pending` opens the body of `header` (generics, inheritance and a
    `where` clause may stand between)."""
    tail = pending[header.end():]
    return re.fullmatch(r"\s*(<[^{]*>)?\s*(:[^{]*)?\s*(where[^{]*)?\s*", tail) is not None


def _full(parent: str, header: re.Match) -> str:
    """The scope-qualified name a header declares (an extension names its type in full)."""
    name = header.group(3)
    return name if header.group(2) == "extension" or not parent else f"{parent}.{name}"


def _private(header: re.Match) -> bool:
    return any(mod.split("(")[0] in ("private", "fileprivate") for mod in header.group(1).split())


_DECL_TOK = re.compile(r"[{};#]")
_IF_DIRECTIVE = re.compile(r"#(if|elseif|else|endif)\b[^\n]*")
_IMPORT_PREFIX = re.compile(r"\bimport\s+$")
_WHERE_TAIL = re.compile(r"\bwhere\b([^{]*)$")
_HEADER_KW = re.compile(r"\b(?:extension|class|struct|enum|actor|protocol|typealias)\b")


def _declared(text: str):
    """Yields ((scope.Name, where, #if branches), line, private) for each type `text` (stripped)
    declares outside functions and closures."""
    scopes: list[str | None] = []
    wheres: list[str] = []
    conditions: list[str] = []
    if_texts: list[str] = []
    local_depth = 0
    pending_start = 0
    line_of: list[int] | None = None

    def line_at(pos: int) -> int:
        nonlocal line_of
        if line_of is None:
            line_of = [0]
            idx = text.find("\n")
            while idx != -1:
                line_of.append(idx + 1)
                idx = text.find("\n", idx + 1)
        return bisect_right(line_of, pos)

    def flush(start: int, end: int, boundary: str):
        """The declarations in `text[start:end]`, the code before `boundary` (a brace, a
        semicolon, an `#if` line or the end): every typealias, and the type whose body a `{`
        opens. Pushes or pops the scope a brace opens or closes."""
        nonlocal local_depth
        where_now = wheres[-1] if wheres else ""
        if local_depth > 0:
            if boundary == "{":
                scopes.append(None)
                local_depth += 1
                wheres.append(where_now)
            elif boundary == "}" and scopes:
                if scopes.pop() is None:
                    local_depth -= 1
                wheres.pop()
            return
        opened = None
        pending = text[start:end]
        if (boundary == "{" and _HEADER_KW.search(pending)) or "typealias" in pending:
            parent = ".".join(scope for scope in scopes if scope)
            last = None
            for m in HEADER.finditer(pending):
                # `import struct Module.Name` (a scoped import) declares nothing.
                if _IMPORT_PREFIX.search(pending[: m.start(2)]):
                    continue
                last = m
                if m.group(2) != "typealias":
                    continue
                yield (_full(parent, m), where_now, tuple(conditions)), line_at(start + m.start(3)), _private(m)
            if boundary == "{" and last and last.group(2) != "typealias" and _opens_here(pending, last):
                where = _WHERE_TAIL.search(pending)
                opened = (_full(parent, last), where.group(1).strip() if where else "")
                if last.group(2) != "extension":
                    yield (opened[0], where_now, tuple(conditions)), line_at(start + last.start(3)), _private(last)
        if boundary == "{":
            scopes.append(opened[0] if opened else None)
            if opened is None:
                local_depth += 1
            wheres.append((opened[1] if opened else "") or where_now)
        elif boundary == "}" and scopes:
            if scopes.pop() is None:
                local_depth -= 1
            wheres.pop()

    pos = 0
    n = len(text)
    while pos < n:
        m = _DECL_TOK.search(text, pos)
        if m is None:
            break
        at = m.start()
        ch = m.group(0)
        if ch == "#":
            if at == 0 or text[at - 1] in "\n \t":
                dm = _IF_DIRECTIVE.match(text, at)
                if dm is not None:
                    yield from flush(pending_start, at, "")
                    kind = dm.group(1)
                    # A branch is named by its #if's condition and its place in it, so the same
                    # branch in two files is one key (both compile together) and others are not.
                    if kind == "if":
                        if_texts.append(" ".join(dm.group(0).split()[1:]))
                        conditions.append(f"{if_texts[-1]}#0")
                    elif kind in ("elseif", "else") and conditions:
                        branch = int(conditions[-1].rsplit("#", 1)[1]) + 1
                        conditions[-1] = f"{if_texts[-1]}#{branch}"
                    elif kind == "endif" and conditions:
                        conditions.pop()
                        if_texts.pop()
                    pending_start = pos = dm.end()
                    continue
            pos = at + 1
        else:
            yield from flush(pending_start, at, ch)
            pending_start = pos = at + 1
    yield from flush(pending_start, len(text), "")


def modules(root: Path) -> dict[str, list[Path]]:
    files = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", *ROOTS],
        capture_output=True, check=True,
    ).stdout.decode().split("\0")
    grouped: dict[str, list[Path]] = defaultdict(list)
    for name in filter(None, files):
        parts = Path(name).parts
        if "Sources" not in parts:
            continue
        at = parts.index("Sources")
        if at + 2 >= len(parts):  # a file directly in Sources/ names no target
            continue
        grouped[str(Path(*parts[: at + 2]))].append(root / name)
    return grouped


def duplicates(files: list[Path], root: Path | None = None):
    seen: dict[tuple, list[str]] = defaultdict(list)
    for path in files:
        try:
            source = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        shown = path.relative_to(root) if root else path
        for key, line, private in _declared(strip(source)):
            if not private:
                seen[key].append(f"{shown}:{line}")
    return {key: places for key, places in seen.items() if len(places) > 1}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("files", nargs="*", type=Path)
    args = parser.parse_args(argv)
    groups = {"(files)": args.files} if args.files else modules(args.root)
    found = 0
    for module, files in sorted(groups.items()):
        for (name, where, _), places in sorted(duplicates(files, None if args.files else args.root).items()):
            found += 1
            scope = f" where {where}" if where else ""
            print(f"{module}: {name}{scope} is declared {len(places)} times: {', '.join(places)}")
    if found:
        print(
            f"check-swift-duplicate-types: {found} type(s) declared twice in one module "
            "(\"invalid redeclaration\"): keep one declaration.",
            file=sys.stderr,
        )
        return 1
    print(f"check-swift-duplicate-types: {sum(map(len, groups.values()))} files in "
          f"{len(groups)} modules, no type declared twice")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
