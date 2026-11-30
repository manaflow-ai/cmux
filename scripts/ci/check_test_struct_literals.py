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
baseline to keep. A test moved out of `X.rs` into `X_tests.rs` adds its lines to a new file but not its literals: a
literal BASE already had in `X.rs` (a crate's `tests.rs`: its `lib.rs`) or in the same file is not new, though
rustfmt rewrapped it. A name defined as a struct more than once counts only when every definition implements Default.

  check_test_struct_literals.py check --base SHA [--head REF]   fail on literals BASE..HEAD adds
  check_test_struct_literals.py list                            every such literal in the working tree (burn-down)

The fast gates run `check` on every feat-cmux-next pull request merged with its base
(scripts/ci/cmux_next_fast_gates.py). The pattern page is cmuxterm-hq
docs/handbook/test-literal-names-every-field.md.
"""
from __future__ import annotations

import argparse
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


def strip_code(text: str) -> str:
    """TEXT with comments, strings and char literals blanked to spaces (newlines kept), so offsets still line up."""
    out = list(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out[i:j] = " " * (j - i)
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out[i:j] = [ch if ch == "\n" else " " for ch in text[i:j]]
            i = j
        elif c == "r" and re.match(r'r#*"', text[i:i + 8]) and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")):
            hashes = re.match(r'r(#*)"', text[i:]).group(1)
            end = text.find('"' + hashes, i + 2 + len(hashes))
            j = n if end < 0 else end + 1 + len(hashes)
            out[i:j] = [ch if ch == "\n" else " " for ch in text[i:j]]
            i = j
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out[i:j] = [ch if ch == "\n" else " " for ch in text[i:j]]
            i = j
        elif c == "'":
            m = re.match(r"'(\\.[^']*|[^\\'\n])'", text[i:i + 12])
            if m:
                out[i:i + m.end()] = " " * m.end()
                i += m.end()
            else:
                i += 1  # a lifetime
        else:
            i += 1
    return "".join(out)


def close_brace(code: str, open_at: int) -> int:
    """The offset of the `}` matching the `{` at OPEN_AT in comment- and string-free CODE (len(code) if none)."""
    depth = 0
    for j in range(open_at, len(code)):
        if code[j] in "{([":
            depth += 1
        elif code[j] in "})]":
            depth -= 1
            if depth == 0:
                return j
    return len(code)


def has_rest(code: str, open_at: int, close_at: int) -> bool:
    """Whether the braces at OPEN_AT..CLOSE_AT hold a top-level `..` (functional update or rest pattern)."""
    depth = 0
    j = open_at + 1
    while j < close_at:
        ch = code[j]
        if ch in "{([":
            depth += 1
        elif ch in "})]":
            depth -= 1
        elif depth == 0 and code.startswith("..", j):
            return True
        j += 1
    return False


def struct_index(repo: Path, paths: list[str], head: str | None = None) -> dict[str, tuple[bool, int, set[str]]]:
    """Each named-field struct defined outside test code in PATHS: name -> (every definition implements Default,
    the fewest named fields of any definition, the files that define it)."""
    index: dict[str, tuple[bool, int, set[str]]] = {}
    impls: set[str] = set()
    test_names: set[str] = set()
    for path in paths:
        text = read_at(repo, head, path)
        if text is None:
            continue
        if "struct" not in text:
            if "Default" in text:
                impls.update(IMPL_DEFAULT.findall(text))
            continue
        impls.update(IMPL_DEFAULT.findall(text))
        code = strip_code(text)
        spans = test_spans(path, code)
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
             lines: set[int] | None) -> list[tuple[int, str, bool]]:
    """(line, name, has Default) for each literal or pattern in PATH's test code that names every field of a
    product struct defined in another file, with MIN_FIELDS or more fields; LINES limits the opening lines
    considered (None: every line). A line carrying OPT_OUT in a comment is left alone."""
    code = strip_code(text)
    spans = test_spans(path, code)
    if not spans:
        return []
    starts = [0]
    for i, ch in enumerate(code):
        if ch == "\n":
            starts.append(i + 1)
    found = []
    for m in LITERAL.finditer(code):
        name = m.group(2)
        known = index.get(name)
        if known is None or known[1] < MIN_FIELDS or path in known[2]:
            continue
        prefix = m.group(1).rstrip(":").rsplit("::", 1)[-1]
        if prefix[:1].isupper() or prefix == "Self":
            continue  # `Enum::Variant {` or `Type::Assoc`: not the struct of that name
        at = m.start()
        if not any(a <= at <= b for a, b in spans):
            continue
        line_start = code.rfind("\n", 0, at) + 1
        if NOT_LITERAL_BEFORE.search(code[line_start:at]):
            continue
        lineno = code.count("\n", 0, at) + 1
        if lines is not None and lineno not in lines:
            continue
        brace = m.end() - 1
        close = close_brace(code, brace)
        if not code[brace + 1:close].strip() or has_rest(code, brace, close):
            continue
        # A block after a condition (`if x == Name {`), not a literal: Rust forbids a bare struct literal there.
        if re.search(r"\b(if|while|match|in)\b[^;{}]*$", code[line_start:at]) and not re.search(r"[=(,]\s*$", code[line_start:at]):
            continue
        line_text = text.splitlines()[lineno - 1] if lineno <= text.count("\n") + 1 else ""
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


def squash(code: str) -> str:
    """CODE with no whitespace and no trailing comma, so a literal rustfmt rewrapped after a move reads the same."""
    return re.sub(r",([)}\]])", r"\1", re.sub(r"\s+", "", code))


def base_code(repo: Path, base: str, path: str) -> str:
    """PATH at BASE and the files its tests came from, squashed: `X.rs` for `X_tests.rs`, the crate root or the
    parent module for `tests.rs`. A literal found there was moved, not written."""
    d, _, name = path.rpartition("/")
    siblings = [path]
    if name.endswith("_tests.rs"):
        siblings.append(f"{d}/{name[: -len('_tests.rs')]}.rs")
    elif name in ("tests.rs", "test.rs"):
        siblings += [f"{d}/{n}" for n in ("lib.rs", "main.rs", "mod.rs")] + [f"{d}.rs"]
    return "".join(squash(strip_code(read_at(repo, base, sib) or "")) for sib in siblings)


def literal_code(text: str, lineno: int, name: str) -> str:
    """The squashed literal of NAME opening on line LINENO of TEXT."""
    code = strip_code(text)
    start = sum(len(line) + 1 for line in code.splitlines()[: lineno - 1])
    m = re.compile(r"\b" + re.escape(name) + r"\s*\{").search(code, start)
    if not m:
        return ""
    return squash(code[m.start(): close_brace(code, m.end() - 1) + 1])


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
        index = struct_index(repo, paths)
        for path in paths:
            text = read_at(repo, None, path)
            if text and "{" in text:
                rows += [(path, line, name, dflt) for line, name, dflt in findings(path, text, index, None)]
        for path, line, name, dflt in rows:
            print(f"{path}:{line}: {name}{'' if dflt else ' (no Default)'}")
        print(f"{len(rows)} test literal(s) of a Default struct name every field", file=sys.stderr)
        return 0
    head = None if args.head == "HEAD" else args.head
    texts = {}
    names: set[str] = set()
    for path, lines in sorted(added_lines(repo, args.base, args.head).items()):
        text = read_at(repo, head, path)
        if not text:
            continue
        code = strip_code(text)
        if not test_spans(path, code):
            continue
        texts[path] = (text, lines)
        for lineno, line in enumerate(code.splitlines(), 1):
            if lineno in lines:
                names.update(m.group(2) for m in LITERAL.finditer(line))
    index = struct_index(repo, defining_files(repo, head, names), head) if names else {}
    for path, (text, lines) in texts.items():
        found = findings(path, text, index, lines)
        if found:
            held = base_code(repo, args.base, path)
            found = [f for f in found if not (lit := literal_code(text, f[0], f[1])) or lit not in held]
        rows += [(path, line, name, dflt) for line, name, dflt in found]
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
