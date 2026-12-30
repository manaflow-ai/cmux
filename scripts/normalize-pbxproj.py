#!/usr/bin/env python3
"""
Validate project syntax, string spelling and object identities, then sort
high-churn sections of project.pbxproj.

Object IDs must be unique across the objects dictionary. Duplicate definitions
silently replace each other in Xcode, and sorting can change which one wins.
Reject them before normalizing or checking the project.

What we sort:
  - Every entry inside PBXBuildFile and PBXFileReference (Xcode picks
    arbitrary order; entries are referenced by UUID so order is irrelevant
    to the build).
  - The files = ( ... ) arrays inside PBXSourcesBuildPhase,
    PBXResourcesBuildPhase, PBXFrameworksBuildPhase, and
    PBXCopyFilesBuildPhase (Xcode reorders these on UI touches; the
    compiler does not care about order).

What we leave alone:
  - PBXGroup children = ( ... ) arrays. Order controls the project
    navigator's visible order; sorting would reorder folders in the UI.
  - All UUIDs and all comment text. We only reorder lines, never
    rewrite identifiers.
  - The objectVersion field, build settings, and every other section.

Idempotent: running twice produces zero diff.
Designed for the OpenStep-pbxproj flavor that Xcode writes by default.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

DEFAULT_PATH = Path("cmux.xcodeproj/project.pbxproj")

ENTRY_COMMENT_RE = re.compile(r"/\*\s*(?P<label>.+?)\s*\*/")
OPENSTEP_TOKEN_RE = re.compile(
    r'(?P<comment>/\*.*?\*/|//[^\n]*)|'
    r'(?P<string>"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\')|'
    r'(?P<data><[0-9A-Fa-f\s]*>)|(?P<punctuation>[{}=;(),])|'
    r'(?P<unquoted>[^\s{}=;(),"\']+)',
    re.DOTALL,
)
# CoreFoundation's CFOldStylePList.c: isValidUnquotedStringCharacter.
# Quoted strings, comments and data literals have separate token branches.
OPENSTEP_UNQUOTED_RE = re.compile(r"[A-Za-z0-9_$/:.\-]+")

# Sections we sort flat. Every entry is a single line of the form
#   <UUID> /* <label> */ = { ... };
FLAT_SECTIONS = (
    "PBXBuildFile",
    "PBXFileReference",
)
_FLAT_SECTIONS_SET = frozenset(FLAT_SECTIONS)

# Build phase sections whose `files = (...)` arrays we sort. Each line
# inside the array looks like
#   <UUID> /* <label> in <phase> */,
BUILD_PHASE_SECTIONS = (
    "PBXSourcesBuildPhase",
    "PBXResourcesBuildPhase",
    "PBXFrameworksBuildPhase",
    "PBXCopyFilesBuildPhase",
)
_BUILD_PHASE_SECTIONS_SET = frozenset(BUILD_PHASE_SECTIONS)
_ALL_SORTED_SECTIONS = _FLAT_SECTIONS_SET | _BUILD_PHASE_SECTIONS_SET
_PUNCT_TOKENS = frozenset(("{", "}", "=", ";", "(", ")", ","))


def validate_token_gap(gap: str, line: int) -> None:
    """The token regex must not silently skip an unmatched quote."""
    if gap.strip():
        leading_space = gap[: len(gap) - len(gap.lstrip())]
        line += leading_space.count("\n")
        raise ValueError(f"unterminated quoted string at line {line}")


def _validate_syntax_tokens(tokens: list[tuple[str, int]]) -> None:
    """Iterative OpenStep dictionary/array/scalar syntax validator (zero per-token call frames)."""
    n = len(tokens)
    punct = _PUNCT_TOKENS

    def fail(idx: int, expected: str) -> None:
        tok, tok_line = tokens[idx]
        found = repr(tok) if tok else "end of file"
        raise ValueError(f"syntax error on line {tok_line}: expected {expected}, found {found}")

    # Stack frames: 0 = after dict value (expect ';', then next key or '}'),
    #               1 = after array item (expect ',' or ')')
    if tokens[0][0] != "{":
        fail(0, "'{'")
    stack: list[int] = [0]
    index = 1
    expect_value = False
    while stack:
        frame = stack[-1]
        if not expect_value:
            if frame == 0:
                tok = tokens[index][0]
                if tok == "}":
                    index += 1
                    stack.pop()
                    if stack:
                        if stack[-1] == 0:
                            if tokens[index][0] != ";":
                                fail(index, "';'")
                            index += 1
                        else:
                            t = tokens[index][0]
                            if t == ")":
                                continue
                            if t != ",":
                                fail(index, "','")
                            index += 1
                    continue
                if not tok or tok in punct:
                    fail(index, "a key or value")
                index += 1
                if tokens[index][0] != "=":
                    fail(index, "'='")
                index += 1
                expect_value = True
            else:
                tok = tokens[index][0]
                if tok == ")":
                    index += 1
                    stack.pop()
                    if stack:
                        if stack[-1] == 0:
                            if tokens[index][0] != ";":
                                fail(index, "';'")
                            index += 1
                        else:
                            t = tokens[index][0]
                            if t == ")":
                                continue
                            if t != ",":
                                fail(index, "','")
                            index += 1
                    continue
                expect_value = True
        else:
            expect_value = False
            tok = tokens[index][0]
            if tok == "{":
                index += 1
                stack.append(0)
            elif tok == "(":
                index += 1
                stack.append(1)
            else:
                if not tok or tok in punct:
                    fail(index, "a key or value")
                index += 1
                if frame == 0:
                    if tokens[index][0] != ";":
                        fail(index, "';'")
                    index += 1
                else:
                    t = tokens[index][0]
                    if t != ")":
                        if t != ",":
                            fail(index, "','")
                        index += 1

    if index < n and tokens[index][0]:
        fail(index, "end of file")


def _validate_all(text: str) -> None:
    """Single-pass tokenization validating syntax first, then spelling and object ID uniqueness."""
    tokens: list[tuple[str, int]] = []
    append_tok = tokens.append
    dictionaries: list[str | None] = []
    in_objects = False
    prev2: str | None = None
    prev1: str | None = None
    previous_group: str | None = None
    definitions: dict[str, int] = {}
    duplicates: list[str] = []
    first_spelling_error: str | None = None
    unquoted_match = OPENSTEP_UNQUOTED_RE.fullmatch

    line = 1
    end = 0
    for match in OPENSTEP_TOKEN_RE.finditer(text):
        mstart = match.start()
        if mstart != end:
            gap = text[end:mstart]
            if gap.strip():
                raise ValueError(f"syntax error on line {line}: unterminated quoted string")
            if "\n" in gap:
                line += gap.count("\n")
            had_gap = True
        else:
            had_gap = False
        token = match.group()
        token_line = line
        if "\n" in token:
            line += token.count("\n")
        end = match.end()
        group = match.lastgroup
        if group == "comment":
            if token.startswith("/*") and not token.endswith("*/"):
                raise ValueError(f"syntax error on line {token_line}: unterminated comment")
            continue
        append_tok((token, token_line))
        if first_spelling_error is None:
            if not had_gap and previous_group in ("unquoted", "string") and group in ("unquoted", "string"):
                first_spelling_error = (
                    f"adjacent scalar tokens at line {token_line}; "
                    "separate quoted and unquoted strings with whitespace or punctuation"
                )
            elif group == "unquoted" and not unquoted_match(token):
                first_spelling_error = (
                    f"invalid unquoted string at line {token_line}; "
                    "enclose strings containing special characters in double quotes"
                )
        if token == "{":
            key = prev2 if prev2 is not None and prev1 == "=" else None
            if key is not None and (key[0] == '"' or key[0] == "'"):
                key = key[1:-1]
            if in_objects and key is not None:
                prev_line = definitions.get(key)
                if prev_line is not None:
                    duplicates.append(
                        f"duplicate object ID {key} (lines {prev_line} and {token_line})"
                    )
                else:
                    definitions[key] = token_line
            dictionaries.append(key)
            in_objects = len(dictionaries) == 2 and dictionaries[0] is None and dictionaries[1] == "objects"
        elif token == "}" and dictionaries:
            dictionaries.pop()
            in_objects = len(dictionaries) == 2 and dictionaries[0] is None and dictionaries[1] == "objects"
        prev2 = prev1
        prev1 = token
        previous_group = group

    tail = text[end:]
    if tail.strip():
        raise ValueError(f"syntax error on line {line}: unterminated quoted string")
    append_tok(("", line + tail.count("\n")))

    _validate_syntax_tokens(tokens)
    if first_spelling_error is not None:
        raise ValueError(first_spelling_error)
    if duplicates:
        raise ValueError("; ".join(duplicates))


def validate_syntax(text: str) -> None:
    """Validate the OpenStep dictionaries, arrays and strings Xcode emits.

    Run on Linux before normalization: balancing braces alone misses a removed
    semicolon and can let malformed projects reach expensive macOS runners.
    Keep token positions for diagnostics without parsing shell-script contents.
    """
    tokens: list[tuple[str, int]] = []
    append_tok = tokens.append
    line = 1
    end = 0
    for match in OPENSTEP_TOKEN_RE.finditer(text):
        mstart = match.start()
        if mstart != end:
            gap = text[end:mstart]
            if gap.strip():
                raise ValueError(f"syntax error on line {line}: unterminated quoted string")
            if "\n" in gap:
                line += gap.count("\n")
        token = match.group()
        token_line = line
        if "\n" in token:
            line += token.count("\n")
        end = match.end()
        if match.lastgroup == "comment":
            if token.startswith("/*") and not token.endswith("*/"):
                raise ValueError(f"syntax error on line {token_line}: unterminated comment")
            continue
        append_tok((token, token_line))
    tail = text[end:]
    if tail.strip():
        raise ValueError(f"syntax error on line {line}: unterminated quoted string")
    append_tok(("", line + tail.count("\n")))
    _validate_syntax_tokens(tokens)


def validate_object_ids(text: str) -> None:
    """Reject repeated keys in the global objects dictionary, not references.

    Track dictionary nesting in the token stream so quoted build scripts,
    comments, and nested TargetAttributes keys cannot masquerade as objects.
    IDs are not restricted to 24 hex characters: older and hand-edited projects
    use shorter IDs, including the collision that broke nightly in #12736.
    """
    dictionaries: list[str | None] = []
    in_objects = False
    prev2: str | None = None
    prev1: str | None = None
    definitions: dict[str, int] = {}
    duplicates: list[str] = []
    unquoted_match = OPENSTEP_UNQUOTED_RE.fullmatch
    line = 1
    end = 0
    previous_group: str | None = None
    for match in OPENSTEP_TOKEN_RE.finditer(text):
        mstart = match.start()
        if mstart != end:
            gap = text[end:mstart]
            validate_token_gap(gap, line)
            if "\n" in gap:
                line += gap.count("\n")
            had_gap = True
        else:
            had_gap = False
        token = match.group()
        token_line = line
        if "\n" in token:
            line += token.count("\n")
        end = match.end()
        group = match.lastgroup
        if group == "comment":
            continue
        if not had_gap and previous_group in ("unquoted", "string") and group in ("unquoted", "string"):
            raise ValueError(
                f"adjacent scalar tokens at line {token_line}; "
                "separate quoted and unquoted strings with whitespace or punctuation"
            )
        if group == "unquoted" and not unquoted_match(token):
            raise ValueError(
                f"invalid unquoted string at line {token_line}; "
                "enclose strings containing special characters in double quotes"
            )
        if token == "{":
            key = prev2 if prev2 is not None and prev1 == "=" else None
            if key is not None and (key[0] == '"' or key[0] == "'"):
                key = key[1:-1]
            if in_objects and key is not None:
                prev_line = definitions.get(key)
                if prev_line is not None:
                    duplicates.append(
                        f"duplicate object ID {key} (lines {prev_line} and {token_line})"
                    )
                else:
                    definitions[key] = token_line
            dictionaries.append(key)
            in_objects = len(dictionaries) == 2 and dictionaries[0] is None and dictionaries[1] == "objects"
        elif token == "}" and dictionaries:
            dictionaries.pop()
            in_objects = len(dictionaries) == 2 and dictionaries[0] is None and dictionaries[1] == "objects"
        prev2 = prev1
        prev1 = token
        previous_group = group
    validate_token_gap(text[end:], line)
    if duplicates:
        raise ValueError("; ".join(duplicates))


def entry_sort_key(line: str) -> tuple[str, str]:
    """Sort lines by their /* comment */ label, then UUID as tie-breaker.

    Falls back to the raw line when no comment is present so we never
    drop or scramble unexpected lines.
    """
    c0 = line.find("/*")
    if c0 >= 0:
        c1 = line.find("*/", c0 + 2)
        if c1 > c0 + 2:
            inner = line[c0 + 2 : c1].strip()
            if inner:
                stripped = line.lstrip()
                sp = stripped.find(" ")
                return (inner.lower(), stripped[:sp] if sp >= 0 else stripped)
    comment = ENTRY_COMMENT_RE.search(line)
    label = comment.group("label").lower() if comment else line.strip().lower()
    stripped = line.lstrip()
    sp = stripped.find(" ")
    return (label, stripped[:sp] if sp >= 0 else stripped)


def sort_flat_section(lines: list[str], section: str) -> list[str]:
    begin = f"/* Begin {section} section */"
    end = f"/* End {section} section */"
    try:
        start = next(i for i, l in enumerate(lines) if l.strip() == begin)
        stop = next(i for i, l in enumerate(lines) if l.strip() == end)
    except StopIteration:
        return lines

    body = lines[start + 1 : stop]
    # Separate content lines from blank lines; blanks are collapsed to a
    # trailing group so they don't interleave with the sorted entries.
    entries = [l for l in body if l.strip()]
    blanks = [l for l in body if not l.strip()]
    entries.sort(key=entry_sort_key)
    new_body = entries + blanks
    return lines[: start + 1] + new_body + lines[stop:]


def sort_build_phase_files(lines: list[str], section: str) -> list[str]:
    begin = f"/* Begin {section} section */"
    end = f"/* End {section} section */"
    try:
        start = next(i for i, l in enumerate(lines) if l.strip() == begin)
        stop = next(i for i, l in enumerate(lines) if l.strip() == end)
    except StopIteration:
        return lines

    out = lines[: start + 1]
    body = lines[start + 1 : stop]
    i = 0
    while i < len(body):
        line = body[i]
        out.append(line)
        if line.strip() == "files = (":
            j = i + 1
            inner = []
            while j < len(body) and body[j].strip() != ");":
                inner.append(body[j])
                j += 1
            inner.sort(key=entry_sort_key)
            out.extend(inner)
            i = j
            continue
        i += 1
    return out + lines[stop:]


def normalize(text: str) -> str:
    _validate_all(text)
    lines = text.splitlines(keepends=True)
    # Locate all target sections in a single pass and sort each section slice in place.
    starts: dict[str, int] = {}
    stops: dict[str, int] = {}
    for idx, line in enumerate(lines):
        if "/* " not in line:
            continue
        stripped = line.strip()
        if stripped.startswith("/* Begin ") and stripped.endswith(" section */"):
            sec = stripped[9:-11]
            if sec in _ALL_SORTED_SECTIONS and sec not in starts:
                starts[sec] = idx
        elif stripped.startswith("/* End ") and stripped.endswith(" section */"):
            sec = stripped[7:-11]
            if sec in _ALL_SORTED_SECTIONS and sec not in stops:
                stops[sec] = idx

    for section in FLAT_SECTIONS:
        start = starts.get(section)
        stop = stops.get(section)
        if start is None or stop is None or stop <= start:
            continue
        body = lines[start + 1 : stop]
        entries = [l for l in body if l.strip()]
        blanks = [l for l in body if not l.strip()]
        entries.sort(key=entry_sort_key)
        lines[start + 1 : stop] = entries + blanks

    for section in BUILD_PHASE_SECTIONS:
        start = starts.get(section)
        stop = stops.get(section)
        if start is None or stop is None or stop <= start:
            continue
        i = start + 1
        while i < stop:
            if lines[i].strip() == "files = (":
                j = i + 1
                while j < stop and lines[j].strip() != ");":
                    j += 1
                if j > i + 1:
                    inner = lines[i + 1 : j]
                    inner.sort(key=entry_sort_key)
                    lines[i + 1 : j] = inner
                i = j
            else:
                i += 1
    return "".join(lines)


def main(argv: list[str]) -> int:
    check_only = "--check" in argv
    positional = [a for a in argv[1:] if not a.startswith("--")]
    path = Path(positional[0]) if positional else DEFAULT_PATH

    if not path.exists():
        print(f"error: not found: {path}", file=sys.stderr)
        return 2

    original = path.read_text()
    try:
        normalized = normalize(original)
    except ValueError as error:
        print(f"error: {path}: {error}", file=sys.stderr)
        return 1

    if check_only:
        if original != normalized:
            print(
                f"error: {path} is not normalized. Run scripts/normalize-pbxproj.py to fix.",
                file=sys.stderr,
            )
            return 1
        return 0

    if original != normalized:
        path.write_text(normalized)
        print(f"normalized: {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
