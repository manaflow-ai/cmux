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
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path



def strip(source: str) -> str:
    """`source` with comments and string literals blanked (newlines kept), so braces and words
    in them are not read as code. Interpolated code inside a string is blanked too."""
    out: list[str] = []
    i, n = 0, len(source)

    def blank(text: str) -> str:
        return "".join("\n" if c == "\n" else " " for c in text)

    while i < n:
        c = source[i]
        if source.startswith("//", i):
            j = source.find("\n", i)
            j = n if j < 0 else j
            out.append(blank(source[i:j]))
            i = j
        elif source.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if source.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif source.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(blank(source[i:j]))
            i = j
        elif c == '"' or (c == "#" and re.match(r'#+"', source[i:])):
            hashes = len(re.match(r"#*", source[i:]).group(0))
            start = i
            i += hashes
            multi = source.startswith('"""', i)
            quote = '"""' if multi else '"'
            i += len(quote)
            close = quote + "#" * hashes
            escape = "\\" + "#" * hashes
            while i < n:
                if source.startswith(escape + "(", i):
                    # Interpolation: skip to its closing parenthesis, strings inside included.
                    i += len(escape) + 1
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
                    i += len(escape) + 1
                elif source.startswith(close, i):
                    i += len(close)
                    break
                elif not multi and source[i] == "\n":
                    break
                else:
                    i += 1
            out.append(blank(source[start:i]))
        else:
            out.append(c)
            i += 1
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


def _declared(text: str):
    """Yields ((scope.Name, where, #if branches), line, private) for each type `text` (stripped)
    declares outside functions and closures."""
    scopes: list[str | None] = []
    wheres: list[str] = []
    conditions: list[str] = []
    if_texts: list[str] = []
    pending_start = 0
    line_of = [0]
    for idx, ch in enumerate(text):
        if ch == "\n":
            line_of.append(idx + 1)

    def line_at(pos: int) -> int:
        lo, hi = 0, len(line_of)
        while lo < hi:
            mid = (lo + hi) // 2
            if line_of[mid] <= pos:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def flush(start: int, end: int, boundary: str):
        """The declarations in `text[start:end]`, the code before `boundary` (a brace, a
        semicolon, an `#if` line or the end): every typealias, and the type whose body a `{`
        opens. Pushes or pops the scope a brace opens or closes."""
        pending = text[start:end]
        local = any(scope is None for scope in scopes)
        where_now = wheres[-1] if wheres else ""
        parent = ".".join(scope for scope in scopes if scope)
        last = None
        for m in HEADER.finditer(pending):
            # `import struct Module.Name` (a scoped import) declares nothing.
            if re.search(r"\bimport\s+$", pending[: m.start(2)]):
                continue
            last = m
            if local or m.group(2) != "typealias":
                continue
            yield (_full(parent, m), where_now, tuple(conditions)), line_at(start + m.start(3)), _private(m)
        opened = None
        if boundary == "{" and last and not local and last.group(2) != "typealias" and _opens_here(pending, last):
            where = re.search(r"\bwhere\b([^{]*)$", pending)
            opened = (_full(parent, last), where.group(1).strip() if where else "")
            if last.group(2) != "extension":
                yield (opened[0], where_now, tuple(conditions)), line_at(start + last.start(3)), _private(last)
        if boundary == "{":
            scopes.append(opened[0] if opened else None)
            wheres.append((opened[1] if opened else "") or where_now)
        elif boundary == "}" and scopes:
            scopes.pop()
            wheres.pop()

    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "#" and (i == 0 or text[i - 1] in "\n \t"):
            m = re.match(r"#(if|elseif|else|endif)\b[^\n]*", text[i:])
            if m:
                yield from flush(pending_start, i, "")
                kind = m.group(1)
                # A branch is named by its #if's condition and its place in it, so the same
                # branch in two files is one key (both compile together) and others are not.
                if kind == "if":
                    if_texts.append(" ".join(m.group(0).split()[1:]))
                    conditions.append(f"{if_texts[-1]}#0")
                elif kind in ("elseif", "else") and conditions:
                    branch = int(conditions[-1].rsplit("#", 1)[1]) + 1
                    conditions[-1] = f"{if_texts[-1]}#{branch}"
                elif kind == "endif" and conditions:
                    conditions.pop()
                    if_texts.pop()
                i += len(m.group(0))
                pending_start = i
                continue
        if c in "{};":
            yield from flush(pending_start, i, c)
            pending_start = i + 1
        i += 1
    yield from flush(pending_start, n, "")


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
