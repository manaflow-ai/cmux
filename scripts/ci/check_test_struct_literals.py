#!/usr/bin/env python3
"""Test struct literals: a Rust test builds a `Default` struct with `..Default::default()`, not by naming every field.

A test literal that names every field compiles only while the struct keeps exactly those fields. One pull request
adds a field and fixes every literal it can see; another, written before that field existed, adds a test that names
the old fields. Each is green alone. Merged together the test target stops compiling (E0063 "missing field"), and
the base is red until someone adds `same_build_installed: false` by hand:

  - 2026-11-27: 4b997674 added `asked` to acpmux's `CapacityFallback`; three hub_integration literals did not name
    it (fixed by cmux#63023).
  - 2026-11-28: cmux#64636 added `UpdateOptions::same_build_installed`; cmux#64711 landed a test built before it
    (E0063 at host_update_tests.rs:1058, fixed by cmux#65161).

A literal ending in `..Default::default()` (a pattern ending in `..`) survives a new field, so this check fails a
pull request that adds, in Rust test code, a struct literal or pattern of a struct that implements `Default` and
does not end with `..`. Test code is a `tests/` directory, a `tests.rs` or `*_tests.rs` file, or a
`#[cfg(test)] mod NAME { ... }` block. Only literals whose opening line the pull request adds count, so there is no
baseline to keep. A name defined as a struct more than once counts only when every definition implements Default.

  check_test_struct_literals.py check --base SHA [--head REF]   fail on literals BASE..HEAD adds
  check_test_struct_literals.py list                            every such literal in the working tree (burn-down)

The fast gates run `check` on every feat-cmux-next pull request merged with its base
(scripts/ci/cmux_next_fast_gates.py). The pattern page is cmuxterm-hq
docs/handbook/test-literal-names-every-field.md.
"""
from __future__ import annotations

import argparse
from bisect import bisect_right
import os
import re
import subprocess
import sys
from pathlib import Path

TEST_PATH = re.compile(r"(^|/)tests/|(^|/)tests?\.rs$|_tests?\.rs$")
STRUCT_DEF_ANY = re.compile(r"(?m)^[ \t]*(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Z]\w*)\s*(?:<[^{;()]*>)?\s*(?:where[^{;()]*)?\{")
# A named field at the struct body's top level: `name: Type` after `{`, `,` or a newline.
FIELD = re.compile(r"(?:^|[{,\n])\s*(?:pub(?:\([^)]*\))?\s+)?(?:r#)?[a-z_]\w*\s*:(?!:)")
MIN_FIELDS = 3
OPT_OUT = "struct-literal-ok"
STRUCT_DEF = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Z]\w*)\s*(?:<[^{;]*>)?\s*(?:where[^{;]*)?\{")
DERIVE_DEFAULT = re.compile(r"#\[derive\([^\]]*\bDefault\b")
IMPL_DEFAULT = re.compile(r"\bimpl(?:\s*<[^>]*>)?\s+(?:[\w:]+::)?Default\s+for\s+([A-Z]\w*)\b")
# `Name {` or `path::Name {`, not after a keyword that makes it a definition or a block.
LITERAL = re.compile(r"(?<![\w:])((?:\w+::)*)([A-Z]\w*)\s*\{")
NOT_LITERAL_BEFORE = re.compile(r"\b(struct|enum|union|impl|trait|for|mod|type|where|dyn|as)\s+(?:[\w:<>, ]*\s)?$|->[^{;]*$|\bfn\b[^{;]*$")
VENDORED = re.compile(r"(^|/)(vendor|third_party|generated)(/|$)")
CFG_TEST_MOD = re.compile(r"#\[cfg\(test\)\]\s*(?:#\[[^\]]*\]\s*)*(?:pub(?:\([^)]*\))?\s+)?mod\s+\w+\s*\{")
HOW_NO_DEFAULT = ("give `{name}` `#[derive(Default)]` (or `#[cfg_attr(test, derive(Default))]`, or a test constructor) and "
                  "end the literal with `..Default::default()`; if every field truly must be spelled out, add a "
                  "`// struct-literal-ok: why` comment on its first line")
HOW = "end it with `..Default::default()` (a pattern: `..`) so a field another change adds does not break it"


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True).stdout


_STRIP_TOKEN = re.compile(
    r"//[^\n]*"
    r"|/\*[\s\S]*?(?:\*/|\Z)"
    r'|"(?:\\[\s\S]|[^"\\])*(?:"|\\(?=\Z)|\Z)'
    r"|'"
    r'|r(#{0,6})"'
)
_CHAR_LIT = re.compile(r"'(\\.[^']*|[^\\'\n])'")
_BRACE_DELIM = re.compile(r"[{}()\[\]]")
_REST_OR_DELIM = re.compile(r"[{}()\[\]]|\.\.")
_COND_BEFORE = re.compile(r"\b(if|while|match|in)\b[^;{}]*$")
_ASSIGN_END = re.compile(r"[=(,]\s*$")
_NEWLINE = re.compile(r"\n")


def _blank_preserving_newlines(seg: str) -> str:
    if "\n" not in seg:
        return " " * len(seg)
    return "\n".join(" " * len(line) for line in seg.split("\n"))


def strip_code(text: str) -> str:
    """TEXT with comments, strings and char literals blanked to spaces (newlines kept), so offsets still line up."""
    n = len(text)
    pos = 0
    last = 0
    parts: list[str] = []
    search = _STRIP_TOKEN.search
    while True:
        m = search(text, pos)
        if m is None:
            break
        start = m.start()
        end = m.end()
        c = text[start]
        if c == "'":
            cm = _CHAR_LIT.match(text, start, min(start + 12, n))
            if cm is not None:
                if start > last:
                    parts.append(text[last:start])
                parts.append(" " * (cm.end() - start))
                last = pos = cm.end()
            else:
                pos = start + 1  # a lifetime
        elif c == "r":
            if start > 0 and (text[start - 1].isalnum() or text[start - 1] == "_"):
                # Preceded by an identifier char (e.g. br"..." or foo_r"..."): not a raw string prefix.
                pos = start + 1
                continue
            hashes = m.group(1)
            close_idx = text.find('"' + hashes, end)
            j = n if close_idx < 0 else close_idx + 1 + len(hashes)
            if start > last:
                parts.append(text[last:start])
            parts.append(_blank_preserving_newlines(text[start:j]))
            last = pos = j
        elif c == "/" and start + 1 < n and text[start + 1] == "/":
            if start > last:
                parts.append(text[last:start])
            parts.append(" " * (end - start))
            last = pos = end
        else:
            if start > last:
                parts.append(text[last:start])
            parts.append(_blank_preserving_newlines(text[start:end]))
            last = pos = end
    if last == 0:
        return text
    if last < n:
        parts.append(text[last:])
    return "".join(parts)


def close_brace(code: str, open_at: int) -> int:
    """The offset of the `}` matching the `{` at OPEN_AT in comment- and string-free CODE (len(code) if none)."""
    depth = 0
    for m in _BRACE_DELIM.finditer(code, open_at):
        if m.group(0) in "{([":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return m.start()
    return len(code)


def has_rest(code: str, open_at: int, close_at: int) -> bool:
    """Whether the braces at OPEN_AT..CLOSE_AT hold a top-level `..` (functional update or rest pattern)."""
    depth = 0
    for m in _REST_OR_DELIM.finditer(code, open_at + 1, close_at):
        tok = m.group(0)
        if tok == "..":
            if depth == 0:
                return True
        elif tok in "{([":
            depth += 1
        else:
            depth -= 1
    return False


def _may_have_tests(path: str, text: str) -> bool:
    return bool(TEST_PATH.search(path)) or "#[cfg(test)]" in text


def _merge_spans(spans: list[tuple[int, int]]) -> list[tuple[int, int]]:
    if len(spans) <= 1:
        return spans
    merged = [spans[0]]
    for a, b in spans[1:]:
        pa, pb = merged[-1]
        if a <= pb:
            if b > pb:
                merged[-1] = (pa, b)
        else:
            merged.append((a, b))
    return merged


def _read_one_disk(repo_str: str, path: str) -> tuple[str, str | None]:
    try:
        with open(os.path.join(repo_str, path), encoding="utf-8", errors="replace") as fh:
            return path, fh.read()
    except OSError:
        return path, None


def _read_many(repo: Path, head: str | None, paths: list[str]) -> dict[str, str]:
    """Read PATHS from the working tree (HEAD is None) or in one `git cat-file --batch` call."""
    if not paths:
        return {}
    if head is None:
        repo_str = str(repo)
        texts: dict[str, str] = {}
        for path in paths:
            _, content = _read_one_disk(repo_str, path)
            if content is not None:
                texts[path] = content
        return texts
    specs = "".join(f"{head}:{path}\n" for path in paths).encode("utf-8")
    blob_data = subprocess.run(
        ["git", "-C", str(repo), "cat-file", "--batch"],
        input=specs, capture_output=True, check=True,
    ).stdout
    texts = {}
    pos = 0
    for path in paths:
        nl = blob_data.index(b"\n", pos)
        header = blob_data[pos:nl].decode("utf-8", errors="replace")
        if header.endswith(" missing"):
            pos = nl + 1
            continue
        size = int(header.rsplit(" ", 1)[1])
        start = nl + 1
        end = start + size
        text = blob_data[start:end].decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        texts[path] = text
        pos = end + 1
    return texts


def struct_index(repo: Path, paths: list[str], head: str | None = None,
                 *, _stripped_cache: dict[str, tuple[str, str]] | None = None,
                 _texts: dict[str, str] | None = None) -> dict[str, tuple[bool, int, set[str]]]:
    """Each named-field struct defined outside test code in PATHS: name -> (every definition implements Default,
    the fewest named fields of any definition, the files that define it)."""
    index: dict[str, tuple[bool, int, set[str]]] = {}
    impls: set[str] = set()
    test_names: set[str] = set()
    loaded = _texts if _texts is not None else (_read_many(repo, head, paths) if head is not None else None)
    repo_str = str(repo)
    for path in paths:
        text = loaded.get(path) if loaded is not None else _read_one_disk(repo_str, path)[1]
        if text is None:
            continue
        if "struct" not in text:
            if "Default" in text:
                impls.update(IMPL_DEFAULT.findall(text))
            if _stripped_cache is not None and "{" in text and _may_have_tests(path, text):
                _stripped_cache[path] = (text, "")
            continue
        if "Default" in text:
            impls.update(IMPL_DEFAULT.findall(text))
        code = strip_code(text)
        if _stripped_cache is not None and "{" in text and _may_have_tests(path, text):
            _stripped_cache[path] = (text, code)
        spans = test_spans(path, code) if _may_have_tests(path, text) else []
        for m in STRUCT_DEF_ANY.finditer(code):
            name = m.group(1)
            if any(a <= m.start() <= b for a, b in spans):
                test_names.add(name)
                continue
            # The attributes: the text since the previous item ended (`}`, `;` or `{`) in the original text.
            cut = max(code.rfind(ch, 0, m.start()) for ch in "};{")
            derives = bool(DERIVE_DEFAULT.search(text[cut + 1:m.start()]))
            brace = m.end() - 1
            body = code[brace + 1:close_brace(code, brace)]
            fields = len(FIELD.findall(body))
            old = index.get(name)
            index[name] = (derives if old is None else old[0] and derives,
                           fields if old is None else min(old[1], fields),
                           ({path} if old is None else old[2] | {path}))
    return {name: (all_default or name in impls, fields, files) for name, (all_default, fields, files) in index.items()
            if name not in test_names}


def test_spans(path: str, code: str) -> list[tuple[int, int]]:
    """Offsets in CODE that are test code: the whole file for a test path, else each `#[cfg(test)] mod` block."""
    if TEST_PATH.search(path):
        return [(0, len(code))]
    spans = []
    for m in CFG_TEST_MOD.finditer(code):
        brace = m.end() - 1
        spans.append((brace, close_brace(code, brace)))
    return spans


def findings(path: str, text: str, index: dict[str, tuple[bool, int, set[str]]],
             lines: set[int] | None, *, _code: str | None = None,
             _spans: list[tuple[int, int]] | None = None) -> list[tuple[int, str, bool]]:
    """(line, name, has Default) for each literal or pattern in PATH's test code that names every field of a
    product struct defined in another file, with MIN_FIELDS or more fields; LINES limits the opening lines
    considered (None: every line). A line carrying OPT_OUT in a comment is left alone."""
    if _code is None and not _may_have_tests(path, text):
        return []
    code = strip_code(text) if _code is None else _code
    spans = test_spans(path, code) if _spans is None else _spans
    if not spans:
        return []
    nl_starts: list[int] | None = None
    raw_lines: list[str] | None = None
    found = []
    for span_start, span_end in _merge_spans(spans):
        for m in LITERAL.finditer(code, span_start, span_end):
            name = m.group(2)
            known = index.get(name)
            if known is None or known[1] < MIN_FIELDS or path in known[2]:
                continue
            prefix = m.group(1).rstrip(":").rsplit("::", 1)[-1]
            if prefix[:1].isupper() or prefix == "Self":
                continue  # `Enum::Variant {` or `Type::Assoc`: not the struct of that name
            at = m.start()
            if nl_starts is None:
                nl_starts = [0, *(nm.start() + 1 for nm in _NEWLINE.finditer(code))]
            lineno = bisect_right(nl_starts, at)
            line_start = nl_starts[lineno - 1]
            before = code[line_start:at]
            if NOT_LITERAL_BEFORE.search(before):
                continue
            if lines is not None and lineno not in lines:
                continue
            brace = m.end() - 1
            close = close_brace(code, brace)
            if not code[brace + 1:close].strip() or has_rest(code, brace, close):
                continue
            # A block after a condition (`if x == Name {`), not a literal: Rust forbids a bare struct literal there.
            if _COND_BEFORE.search(before) and not _ASSIGN_END.search(before):
                continue
            if raw_lines is None:
                raw_lines = text.splitlines()
            line_text = raw_lines[lineno - 1] if lineno <= len(raw_lines) else ""
            if OPT_OUT in line_text:
                continue
            found.append((lineno, name, known[0]))
    return found


def rust_files(repo: Path) -> list[str]:
    return [p for p in git(repo, "ls-files", "-z", "--", "*.rs").split("\0") if p and not VENDORED.search(p)]


def added_lines(repo: Path, base: str, head: str) -> dict[str, set[int]]:
    """Each Rust file BASE..HEAD adds or changes, with the line numbers (in HEAD) of its added lines."""
    out = git(repo, "diff", "--unified=0", "--no-color", "--diff-filter=AMR", "-M", base, head, "--", "*.rs")
    added: dict[str, set[int]] = {}
    path = None
    for line in out.splitlines():
        if line.startswith("+++ "):
            path = line[6:] if line.startswith("+++ b/") else None
        elif line.startswith("@@") and path:
            m = re.search(r"\+(\d+)(?:,(\d+))?", line)
            start, count = int(m.group(1)), int(m.group(2) or 1)
            added.setdefault(path, set()).update(range(start, start + count))
    return added


def defining_files(repo: Path, head: str | None, names: set[str]) -> list[str]:
    """The Rust files at HEAD (None: the working tree) that define, or implement Default for, any of NAMES: one
    `git grep` instead of reading every file."""
    alt = "|".join(sorted(names))
    pattern = rf"(struct|Default for)[[:space:]]+({alt})([^[:alnum:]_]|$)"
    args = ["grep", "-l", "-E", "-z", pattern, *([head] if head else []), "--", "*.rs"]
    try:
        out = git(repo, *args)
    except subprocess.CalledProcessError:
        return []  # no match (exit 1)
    prefix = f"{head}:" if head else ""
    files = [p[len(prefix):] if p.startswith(prefix) else p for p in out.split("\0") if p]
    return [p for p in files if not VENDORED.search(p)]


def read_at(repo: Path, head: str | None, path: str) -> str | None:
    try:
        if head is None:
            return (repo / path).read_text(errors="replace")
        return git(repo, "show", f"{head}:{path}")
    except (OSError, subprocess.CalledProcessError):
        return None


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--base", required=True)
    c.add_argument("--head", default="HEAD")
    sub.add_parser("list")
    ap.add_argument("--repo", default=".")
    args = ap.parse_args(argv)
    repo = Path(args.repo).resolve()
    rows = []
    if args.cmd == "list":
        paths = rust_files(repo)
        cached: dict[str, tuple[str, str]] = {}
        index = struct_index(repo, paths, _stripped_cache=cached)
        for path in paths:
            entry = cached.get(path)
            if entry is None:
                continue
            text, code = entry
            rows += [(path, line, name, dflt)
                     for line, name, dflt in findings(path, text, index, None, _code=code or None)]
        for path, line, name, dflt in rows:
            print(f"{path}:{line}: {name}{'' if dflt else ' (no Default)'}")
        print(f"{len(rows)} test literal(s) of a Default struct name every field", file=sys.stderr)
        return 0
    head = None if args.head == "HEAD" else args.head
    added = added_lines(repo, args.base, args.head)
    added_paths = sorted(added)
    loaded_added = _read_many(repo, head, added_paths) if head is not None else None
    texts: dict[str, tuple[str, set[int], str, list[tuple[int, int]]]] = {}
    names: set[str] = set()
    for path in added_paths:
        lines = added[path]
        text = loaded_added.get(path) if loaded_added is not None else read_at(repo, None, path)
        if not text or not _may_have_tests(path, text):
            continue
        code = strip_code(text)
        spans = test_spans(path, code)
        if not spans:
            continue
        texts[path] = (text, lines, code, spans)
        for lineno, line in enumerate(code.splitlines(), 1):
            if lineno in lines:
                names.update(m.group(2) for m in LITERAL.finditer(line))
    index = struct_index(repo, defining_files(repo, head, names), head) if names else {}
    for path, (text, lines, code, spans) in texts.items():
        rows += [(path, line, name, dflt)
                 for line, name, dflt in findings(path, text, index, lines, _code=code, _spans=spans)]
    for path, line, name, dflt in rows:
        how = HOW if dflt else HOW_NO_DEFAULT.format(name=name)
        print(f"::error file={path},line={line}::{path}:{line}: this test builds `{name}` (defined in another file) "
              f"naming every field, so a field another pull request adds breaks the build; {how}")
    if rows:
        print(f"test struct literals: {len(rows)} new literal(s) name every field of a Default struct "
              f"(cmuxterm-hq docs/handbook/test-literal-names-every-field.md)", file=sys.stderr)
        return 1
    print("test struct literals: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
