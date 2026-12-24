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
import contextlib
import multiprocessing
import os
import re
import subprocess
import sys
import threading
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


_SIMPLE_STRIP_RE = re.compile(r'//[^\n]*|"(?:\\.|[^"\\\n])*\\?"?')


def _simple_blank(match: re.Match) -> str:
    return " " * len(match.group(0))


def strip(source: str) -> str:
    """`source` with comments and string literals blanked (newlines kept), so braces and words
    in them are not read as code. Interpolated code inside a string is blanked too."""
    if "//" not in source and "/*" not in source and '"' not in source:
        return source
    if (
        "/*" not in source
        and '#"' not in source
        and '"""' not in source
        and "\\(" not in source
        and "\\\n" not in source
    ):
        return _SIMPLE_STRIP_RE.sub(_simple_blank, source)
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
                            c = source[i]
                            if c == "(":
                                depth += 1
                            elif c == ")":
                                depth -= 1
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
                            c = source[i]
                            if c == "(":
                                depth += 1
                            elif c == ")":
                                depth -= 1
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


_OPENS_HERE_RE = re.compile(r"\s*(<[^{]*>)?\s*(:[^{]*)?\s*(where[^{]*)?\s*")
_TYPE_DECL_KW_B = (b"struct", b"class", b"enum", b"actor", b"protocol", b"typealias")


def _opens_here(pending: str, header: re.Match) -> bool:
    """Whether the brace after `pending` opens the body of `header` (generics, inheritance and a
    `where` clause may stand between)."""
    return _OPENS_HERE_RE.fullmatch(pending, header.end()) is not None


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
    scopes: list[str] = []
    wheres: list[str] = []
    conditions: list[str] = []
    if_texts: list[str] = []
    local_depth = 0
    pending_start = 0
    last_line_pos = 0
    last_line_no = 1
    has_typealias = "typealias" in text
    tok_search = _DECL_TOK.search
    header_kw_search = _HEADER_KW.search
    header_finditer = HEADER.finditer
    import_prefix_search = _IMPORT_PREFIX.search
    where_tail_search = _WHERE_TAIL.search
    if_directive_match = _IF_DIRECTIVE.match

    def line_at(pos: int) -> int:
        nonlocal last_line_pos, last_line_no
        if pos >= last_line_pos:
            last_line_no += text.count("\n", last_line_pos, pos)
            last_line_pos = pos
            return last_line_no
        return text.count("\n", 0, pos) + 1

    pos = 0
    n = len(text)
    while pos < n:
        m = tok_search(text, pos)
        if m is None:
            break
        at = m.start()
        ch = text[at]
        if ch == "#":
            if at == 0 or text[at - 1] in "\n \t":
                dm = if_directive_match(text, at)
                if dm is not None:
                    if local_depth == 0 and has_typealias:
                        pending = text[pending_start:at]
                        if "typealias" in pending:
                            where_now = wheres[-1] if wheres else ""
                            parent = ".".join(scopes)
                            cond_t = tuple(conditions)
                            for hm in header_finditer(pending):
                                if hm.group(2) != "typealias" or import_prefix_search(pending, 0, hm.start(2)):
                                    continue
                                yield (_full(parent, hm), where_now, cond_t), line_at(pending_start + hm.start(3)), _private(hm)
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
            continue

        if local_depth > 0:
            if ch == "{":
                local_depth += 1
            elif ch == "}":
                local_depth -= 1
            pending_start = pos = at + 1
            continue

        where_now = wheres[-1] if wheres else ""
        opened: tuple[str, str] | None = None
        is_open = ch == "{"
        if is_open or has_typealias:
            pending = text[pending_start:at]
            if (is_open and header_kw_search(pending)) or (has_typealias and "typealias" in pending):
                parent = ".".join(scopes)
                cond_t = tuple(conditions)
                last = None
                for hm in header_finditer(pending):
                    # `import struct Module.Name` (a scoped import) declares nothing.
                    if import_prefix_search(pending, 0, hm.start(2)):
                        continue
                    last = hm
                    if hm.group(2) != "typealias":
                        continue
                    yield (_full(parent, hm), where_now, cond_t), line_at(pending_start + hm.start(3)), _private(hm)
                if is_open and last and last.group(2) != "typealias" and _opens_here(pending, last):
                    where = where_tail_search(pending)
                    opened = (_full(parent, last), where.group(1).strip() if where else "")
                    if last.group(2) != "extension":
                        yield (opened[0], where_now, cond_t), line_at(pending_start + last.start(3)), _private(last)
        if is_open:
            if opened is None:
                local_depth = 1
            else:
                scopes.append(opened[0])
                wheres.append(opened[1] or where_now)
        elif ch == "}" and scopes:
            scopes.pop()
            wheres.pop()
        pending_start = pos = at + 1

    if local_depth == 0 and has_typealias and pending_start < n:
        pending = text[pending_start:n]
        if "typealias" in pending:
            where_now = wheres[-1] if wheres else ""
            parent = ".".join(scopes)
            cond_t = tuple(conditions)
            for hm in header_finditer(pending):
                if hm.group(2) != "typealias" or import_prefix_search(pending, 0, hm.start(2)):
                    continue
                yield (_full(parent, hm), where_now, cond_t), line_at(pending_start + hm.start(3)), _private(hm)


def _modules_str(root: Path) -> dict[str, list[str]]:
    files = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", *ROOTS],
        capture_output=True, check=True,
    ).stdout.decode("utf-8", errors="surrogateescape").split("\0")
    grouped: dict[str, list[str]] = defaultdict(list)
    root_prefix = str(root).rstrip(os.sep) + os.sep
    for name in files:
        if not name or "Sources/" not in name:
            continue
        parts = name.split("/")
        try:
            at = parts.index("Sources")
        except ValueError:
            continue
        if at + 2 >= len(parts):  # a file directly in Sources/ names no target
            continue
        grouped["/".join(parts[: at + 2])].append(root_prefix + name)
    return grouped


def modules(root: Path) -> dict[str, list[Path]]:
    files = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", *ROOTS],
        capture_output=True, check=True,
    ).stdout.decode().split("\0")
    grouped: dict[str, list[Path]] = defaultdict(list)
    root_prefix = str(root).rstrip(os.sep) + os.sep
    for name in files:
        if not name or "Sources/" not in name:
            continue
        parts = name.split("/")
        try:
            at = parts.index("Sources")
        except ValueError:
            continue
        if at + 2 >= len(parts):  # a file directly in Sources/ names no target
            continue
        grouped["/".join(parts[: at + 2])].append(Path(root_prefix + name))
    return grouped


_CANDIDATE_DECL_B = re.compile(
    rb"\b(?:class|struct|enum|actor|protocol|typealias)\s+([A-Za-z_][A-Za-z0-9_.\x80-\xff]*)"
)
_KW_COMMENT_GAP_B = re.compile(
    rb"\b(?:class|struct|enum|actor|protocol|typealias)\s*(?:/\*|//)"
)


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


def _has_type_decl_kw_b(raw_b: bytes) -> bool:
    return (
        b"struct" in raw_b
        or b"class" in raw_b
        or b"enum" in raw_b
        or b"actor" in raw_b
        or b"protocol" in raw_b
        or b"typealias" in raw_b
    )


def duplicates(files: list[Path], root: Path | None = None):
    seen: dict[tuple, list[str]] = defaultdict(list)
    root_prefix = (str(root).rstrip(os.sep) + os.sep) if root is not None else None
    prefix_len = len(root_prefix) if root_prefix is not None else 0
    # Pass 1: collect candidate leaf type names across the module in raw bytes (strict over-approximation).
    # Only files sharing a candidate name with another declaration in the module (or having a comment
    # immediately after a declaration keyword) need full comment/string stripping and scope parsing.
    name_counts: dict[bytes, int] = {}
    entries: list[tuple[Path, bytes, list[bytes], bool]] = []
    for path in files:
        try:
            with open(path, "rb") as handle:
                raw_b = handle.read()
        except OSError:
            continue
        if not _has_type_decl_kw_b(raw_b):
            continue
        force_full = (b"/*" in raw_b or b"//" in raw_b) and _KW_COMMENT_GAP_B.search(raw_b) is not None
        names: list[bytes] = []
        for m in _CANDIDATE_DECL_B.finditer(raw_b):
            leaf = m.group(1).rsplit(b".", 1)[-1]
            names.append(leaf)
            name_counts[leaf] = name_counts.get(leaf, 0) + 1
        if force_full or names:
            entries.append((path, raw_b, names, force_full))

    # Step 2a: parse any comment-gap files first so their real declared leaf names are counted in name_counts.
    force_parsed: dict[int, list[tuple[tuple, int, bool]]] = {}
    for idx, (_, raw_b, _, force_full) in enumerate(entries):
        if not force_full:
            continue
        try:
            source = raw_b.decode("utf-8")
        except UnicodeDecodeError:
            force_parsed[idx] = []
            continue
        if "\r" in source:
            source = source.replace("\r\n", "\n").replace("\r", "\n")
        decls = list(_declared(strip(source)))
        force_parsed[idx] = decls
        for key, _, private in decls:
            if not private:
                leaf_b = key[0].rsplit(".", 1)[-1].encode("utf-8")
                name_counts[leaf_b] = name_counts.get(leaf_b, 0) + 1

    # Step 2b: in exact original file order, parse only files that can possibly participate in a duplicate.
    for idx, (path, raw_b, names, force_full) in enumerate(entries):
        if not force_full and not any(name_counts[n] >= 2 for n in names):
            continue
        if root_prefix is not None:
            path_str = str(path)
            shown: str | Path = path_str[prefix_len:] if path_str.startswith(root_prefix) else Path(path).relative_to(root)
        else:
            shown = path
        if force_full:
            decls_iter = force_parsed[idx]
        else:
            try:
                source = raw_b.decode("utf-8")
            except UnicodeDecodeError:
                continue
            if "\r" in source:
                source = source.replace("\r\n", "\n").replace("\r", "\n")
            decls_iter = _declared(strip(source))
        for key, line, private in decls_iter:
            if not private:
                seen[key].append(f"{shown}:{line}")
    return {key: places for key, places in seen.items() if len(places) > 1}


_DUP_TASKS: list[tuple[list[tuple[str, list[Path]]], Path | None]] | None = None


def _duplicates_batch_idx(idx: int) -> list[tuple[str, dict[tuple, list[str]]]]:
    assert _DUP_TASKS is not None
    return _duplicates_batch(_DUP_TASKS[idx])


def _duplicates_batch(
    task: tuple[list[tuple[str, list[Path]]], Path | None],
) -> list[tuple[str, dict[tuple, list[str]]]]:
    batch, root = task
    out: list[tuple[str, dict[tuple, list[str]]]] = []
    for module, files in batch:
        dups = duplicates(files, root)
        if dups:
            out.append((module, dups))
    return out


def main(argv: list[str]) -> int:
    global _DUP_TASKS
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("files", nargs="*", type=Path)
    args = parser.parse_args(argv)
    groups = {"(files)": args.files} if args.files else _modules_str(args.root)
    root_arg = None if args.files else args.root
    sorted_groups = sorted(groups.items())
    total_files = sum(len(files) for _, files in sorted_groups)
    workers = min(os.cpu_count() or 1, 8)
    module_dups: list[tuple[str, dict[tuple, list[str]]]] = []
    if (
        total_files >= 256
        and len(sorted_groups) >= 4
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_duplicates_batch_idx", None) is _duplicates_batch_idx
    ):
        # Balance batches by file count so large modules don't straggle behind small ones.
        buckets: list[list[tuple[str, list[Path]]]] = [[] for _ in range(workers * 2)]
        bucket_sizes = [0] * (workers * 2)
        for item in sorted(sorted_groups, key=lambda pair: -len(pair[1])):
            idx = min(range(len(buckets)), key=bucket_sizes.__getitem__)
            buckets[idx].append(item)
            bucket_sizes[idx] += len(item[1])
        tasks = [(b, root_arg) for b in buckets if b]
        prev_tasks = _DUP_TASKS
        _DUP_TASKS = tasks
        try:
            with _managed_fork_pool(workers) as pool:
                if pool is not None:
                    for res in pool.map(_duplicates_batch_idx, range(len(tasks))):
                        module_dups.extend(res)
                    module_dups.sort(key=lambda pair: pair[0])
                else:
                    module_dups = _duplicates_batch((sorted_groups, root_arg))
        finally:
            _DUP_TASKS = prev_tasks
    else:
        module_dups = _duplicates_batch((sorted_groups, root_arg))
    found = 0
    for module, dups in module_dups:
        for (name, where, _), places in sorted(dups.items()):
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
