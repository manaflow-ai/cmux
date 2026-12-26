#!/usr/bin/env python3
"""Diff-scoped motion-literal scanner for webviews TS/TSX files.

Mirrors `scriptMotionFindings` in `webviews/scripts/check-design-tokens.ts` in pure Python so
`scripts/cmux-next/prepush-gate.py` and `scripts/cmux-next/preflight.py` can catch newly introduced
hand-typed motion-scale literals in <0.1 s before `git push`, with zero `node_modules` dependency
and zero untrusted code execution from the pushed tree.

Counts (`motion-literal`, zero baseline rows in `webviews/scripts/design-tokens-baseline.jsonl`):
  string  a string or template chunk holding a motion-scale step as CSS time (80/120/180/240 ms or
          0.08/0.12/0.18/0.24 s, "180 ms" in prose too) or a scale cubic-bezier() curve, outside
          `var(--cmux-{motion,ease,spinner}-*, <fallback>)`.
  number  a bare scale-step number (80/120/180/240) bound to an ms/duration-like name
          (`FOLD_MS`, `durationMs`, `cachedLagMs = 120`, `{ atMs: 120 }`, `duration: 180`) or
          asserted via `expect(x.durationMs).toBe(180)`.

Lines carrying `motion-allow: <reason>` or `motion: allow <reason>` on the same or preceding line
are reviewed exceptions. Generated files (`*.generated.ts`, `*.d.ts`, `generated/`, `node_modules/`)
are skipped.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from pathlib import Path

SCALE_JSON_REL = "schemas/motion-scale/motion-scale.json"
DEFAULT_SCALE_MS: frozenset[float] = frozenset({80.0, 120.0, 180.0, 240.0})
DEFAULT_CURVES: tuple[tuple[float, ...], ...] = (
    (0, 0, 0.58, 1),
    (0.16, 1, 0.3, 1),
)

SCRIPT_SKIP = re.compile(r"(?:^|/)(?:node_modules|generated)/|\.generated\.ts$|\.d\.ts$")
MOTION_ALLOW = re.compile(r"motion(?::\s*allow|-allow:)\s*\S")
MS_NAME = re.compile(r"(?:^|_)MS$|[a-z]Ms$|^ms$|[Dd]uration$|DURATION$")
MOTION_TIME = re.compile(r"(?<![\w.$-])(\d+(?:\.\d+)?|\.\d+) ?(ms|s)\b")
SCALE_FALLBACK = re.compile(r"var\(\s*--cmux-(?:motion|ease|spinner)-[\w-]+\s*,(?:[^()]|\([^()]*\))*\)")
EXPECT_MATCHERS = frozenset({
    "toBe",
    "toEqual",
    "toBeCloseTo",
    "toBeLessThanOrEqual",
    "toBeGreaterThanOrEqual",
})

# Sound pre-filter hints (mirroring mayHaveScriptMotion in check-design-tokens.ts).
SCRIPT_MOTION_NUM_NAME_HINT = re.compile(r"(?:MS|[a-z]Ms|\bms|[Dd]uration|DURATION)\b")
RAW_MOTION_TIME = re.compile(r"(?<![\d.])(\d+(?:\.\d+)?|\.\d+) ?(ms|s)\b")
STRING_CHAR_ESCAPE = re.compile(r"\\u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})|\\(?:x[0-7][0-9a-fA-F]|0?[1-7][0-7]|1[0-7][0-7]|\r?\n)")

# Binary / postfix tokens that mean a numeric literal is part of a larger expression, not a sole binding value.
EXPR_CONTINUATION = frozenset({
    "+", "-", "*", "/", "%", "**", "&", "|", "^", "<<", ">>", ">>>",
    "&&", "||", "??", "?", "==", "===", "!=", "!==", "<", "<=", ">", ">=",
    ".", "?.", "(", "[",
})
# Tokens after which `/` starts a regex literal rather than division.
REGEX_PRECEDERS = frozenset({
    "(", "[", "{", ",", ";", ":", "=", "!", "?", "&", "|", "^", "~",
    "+", "-", "*", "%", "**", "<", ">", "==", "===", "!=", "!==",
    "<=", ">=", "&&", "||", "??", "=>", "...",
    "return", "case", "throw", "in", "of", "typeof", "void", "delete", "new", "await", "yield",
})
# Keywords/modifiers that cannot be a property name before `=`.
DECLARATION_KEYWORDS = frozenset({
    "const", "let", "var", "return", "throw", "case", "typeof", "void", "delete",
    "in", "of", "new", "await", "yield", "extends", "implements", "type", "interface",
})

_IDENT_RE = re.compile(r"[#$A-Za-z_][A-Za-z0-9_$]*")
_NUM_RE = re.compile(
    r"0[xX][0-9a-fA-F]+(?:_[0-9a-fA-F]+)*"
    r"|0[bB][01]+(?:_[01]+)*"
    r"|0[oO][0-7]+(?:_[0-7]+)*"
    r"|(?:\d+(?:_\d+)*(?:\.(?:\d+(?:_\d+)*)?)?|\.\d+(?:_\d+)*)(?:[eE][+-]?\d+(?:_\d+)*)?"
)
_MULTI_PUNCT = (
    "===", "!==", ">>>", "...", "**=", "<<=", ">>=", "&&=", "||=", "??=",
    "==", "!=", "<=", ">=", "&&", "||", "??", "=>", "**", "<<", ">>",
    "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "?.", "++", "--",
)


@dataclass(frozen=True)
class MotionScale:
    ms: frozenset[float]
    curve: re.Pattern[str]
    num_hint: re.Pattern[str]


@dataclass(frozen=True)
class MotionFinding:
    file: str
    line: int
    property: str  # "string" or "number"
    value: str

    def key(self) -> tuple[str, str, str]:
        return (self.file, self.property, self.value)

    def format(self) -> str:
        return f"{self.file}:{self.line}: motion-literal ({self.property}) {self.value}"


def _build_scale(ms_values: set[float], curves: list[tuple[float, ...]]) -> MotionScale:
    clean_ms = frozenset(float(v) for v in ms_values if v > 0)
    parts: list[str] = []
    seen: set[str] = set()
    for curve in curves:
        pat = r"\s*,\s*".join(re.escape(_fmt_num(p)) for p in curve)
        if pat not in seen:
            seen.add(pat)
            parts.append(pat)
    curve_re = re.compile(rf"cubic-bezier\(\s*(?:{'|'.join(parts)})\s*\)") if parts else re.compile(r"(?!)")
    num_alts = "|".join(re.escape(_fmt_num(v)) for v in sorted(clean_ms))
    num_hint = re.compile(rf"(?<!\d)0*(?:{num_alts})(?!\d)") if num_alts else re.compile(r"(?!)")
    return MotionScale(ms=clean_ms, curve=curve_re, num_hint=num_hint)


def _fmt_num(v: float) -> str:
    if float(v).is_integer():
        return str(int(v))
    return str(v)


def load_scale_from_text(text: str | None) -> MotionScale:
    if not text:
        return _build_scale(set(DEFAULT_SCALE_MS), list(DEFAULT_CURVES))
    try:
        data = json.loads(text)
        if not isinstance(data, dict):
            return _build_scale(set(DEFAULT_SCALE_MS), list(DEFAULT_CURVES))
        ms_values: set[float] = set()
        for step in data.get("steps", ()):
            if isinstance(step, dict) and isinstance(step.get("ms"), (int, float)):
                ms_values.add(float(step["ms"]))
        for key in ("settle", "send"):
            section = data.get(key)
            if isinstance(section, dict) and isinstance(section.get("ms"), (int, float)):
                ms_values.add(float(section["ms"]))
        curves: list[tuple[float, ...]] = []
        settle_obj = data.get("settle") if isinstance(data.get("settle"), dict) else {}
        send_obj = data.get("send") if isinstance(data.get("send"), dict) else {}
        for raw_curve in (
            data.get("easeOut"),
            settle_obj.get("bezier"),
            send_obj.get("ease"),
        ):
            if isinstance(raw_curve, list) and raw_curve:
                curves.append(tuple(float(x) for x in raw_curve))
    except (ValueError, TypeError):
        return _build_scale(set(DEFAULT_SCALE_MS), list(DEFAULT_CURVES))
    return _build_scale(ms_values or set(DEFAULT_SCALE_MS), curves or list(DEFAULT_CURVES))


def load_scale(root: Path) -> MotionScale:
    path = root / SCALE_JSON_REL
    if path.is_file():
        return load_scale_from_text(path.read_text(encoding="utf-8"))
    return load_scale_from_text(None)


def is_scannable_webviews_script(rel: str) -> bool:
    norm = rel.replace("\\", "/")
    if not (norm.startswith("webviews/src/") or norm.startswith("webviews/test/")):
        return False
    if not (norm.endswith(".ts") or norm.endswith(".tsx")):
        return False
    return not SCRIPT_SKIP.search(norm)


def motion_literals_in_text(text: str, scale: MotionScale) -> list[str]:
    bare = SCALE_FALLBACK.sub("\u00a7", text)
    found: list[str] = []
    for match in MOTION_TIME.finditer(bare):
        ms = float(match.group(1)) * (1000.0 if match.group(2).lower() == "s" else 1.0)
        if round(ms, 3) in scale.ms:
            found.append(match.group(0))
    for match in scale.curve.finditer(bare):
        found.append(re.sub(r"\s+", " ", match.group(0)))
    return found


def _may_have_script_motion(source: str, scale: MotionScale) -> bool:
    if STRING_CHAR_ESCAPE.search(source):
        return True
    if "cubic-bezier(" in source:
        return True
    for match in RAW_MOTION_TIME.finditer(source):
        ms = float(match.group(1)) * (1000.0 if match.group(2) == "s" else 1.0)
        if round(ms, 3) in scale.ms:
            return True
    if SCRIPT_MOTION_NUM_NAME_HINT.search(source):
        if scale.num_hint.search(source):
            return True
        if any(x in source for x in ("0x", "0X", "0b", "0B", "0o", "0O", "_", "e", "E")):
            return True
    return False


def _decode_js_escapes(raw: str) -> str:
    if "\\" not in raw:
        return raw
    out: list[str] = []
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch != "\\" or i + 1 >= n:
            out.append(ch)
            i += 1
            continue
        nxt = raw[i + 1]
        if nxt == "\n":
            i += 2
            continue
        if nxt == "\r":
            i += 3 if i + 2 < n and raw[i + 2] == "\n" else 2
            continue
        if nxt == "n":
            out.append("\n")
            i += 2
        elif nxt == "r":
            out.append("\r")
            i += 2
        elif nxt == "t":
            out.append("\t")
            i += 2
        elif nxt == "x" and i + 3 < n:
            try:
                out.append(chr(int(raw[i + 2:i + 4], 16)))
                i += 4
            except ValueError:
                out.append(nxt)
                i += 2
        elif nxt == "u":
            if i + 2 < n and raw[i + 2] == "{":
                end = raw.find("}", i + 3)
                if end != -1:
                    try:
                        out.append(chr(int(raw[i + 3:end], 16)))
                        i = end + 1
                        continue
                    except ValueError:
                        pass
            elif i + 5 < n:
                try:
                    out.append(chr(int(raw[i + 2:i + 6], 16)))
                    i += 6
                    continue
                except ValueError:
                    pass
            out.append(nxt)
            i += 2
        else:
            out.append(nxt)
            i += 2
    return "".join(out)


def _parse_js_number(raw: str) -> float | None:
    clean = raw.replace("_", "")
    try:
        if clean.startswith(("0x", "0X")):
            return float(int(clean, 16))
        if clean.startswith(("0b", "0B")):
            return float(int(clean, 2))
        if clean.startswith(("0o", "0O")):
            return float(int(clean, 8))
        return float(clean)
    except ValueError:
        return None


@dataclass(frozen=True)
class _Tok:
    kind: str  # "id", "num", "str", "tpl", "punct", "regex"
    text: str
    line: int
    num: float | None = None
    start: int = 0
    end: int = 0


def _tokenize_ts(source: str) -> list[_Tok]:
    """Lightweight TS/TSX tokenizer tracking comments, strings, templates (with ${} nesting), and regexes."""
    tokens: list[_Tok] = []
    n = len(source)
    i = 0
    line = 1
    # Stack of remaining `{` depths for active `${ ... }` template interpolations.
    tpl_brace_stack: list[int] = []

    def prev_allows_regex() -> bool:
        if not tokens:
            return True
        last = tokens[-1]
        if last.kind == "punct":
            return last.text in REGEX_PRECEDERS
        if last.kind == "id":
            return last.text in REGEX_PRECEDERS
        return False

    while i < n:
        ch = source[i]
        if ch == "\n":
            line += 1
            i += 1
            continue
        if ch in " \t\r\f\v":
            i += 1
            continue

        # Comments
        if ch == "/" and i + 1 < n:
            nxt = source[i + 1]
            if nxt == "/":
                end = source.find("\n", i + 2)
                if end == -1:
                    break
                i = end
                continue
            if nxt == "*":
                end = source.find("*/", i + 2)
                if end == -1:
                    break
                line += source.count("\n", i + 2, end)
                i = end + 2
                continue
            # Never treat a JSX closing tag `</tag>` or `</>` as a regex literal.
            if not (i > 0 and source[i - 1] == "<") and prev_allows_regex():
                # Scan regex literal /.../flags
                j = i + 1
                in_class = False
                closed = False
                while j < n and source[j] != "\n":
                    c = source[j]
                    if c == "\\":
                        j += 2
                        continue
                    if c == "[":
                        in_class = True
                    elif c == "]":
                        in_class = False
                    elif c == "/" and not in_class:
                        j += 1
                        while j < n and source[j].isalpha():
                            j += 1
                        closed = True
                        break
                    j += 1
                if closed:
                    tokens.append(_Tok("regex", source[i:j], line, None, i, j))
                    i = j
                    continue

        # Single / double quoted strings (cannot span an unescaped newline in JS/TS;
        # breaking on raw newline also prevents JSX text apostrophes like `turn's` from
        # eating across subsequent lines).
        if ch in ("'", '"'):
            start_line = line
            quote = ch
            j = i + 1
            closed = False
            while j < n:
                c = source[j]
                if c == "\\":
                    if j + 1 < n and source[j + 1] == "\n":
                        line += 1
                    j += 2
                    continue
                if c == quote:
                    closed = True
                    break
                if c == "\n":
                    break
                j += 1
            if closed:
                decoded = _decode_js_escapes(source[i + 1:j])
                tokens.append(_Tok("str", decoded, start_line))
                i = j + 1
            else:
                i += 1
            continue

        # Template literal start or continuation after closing `}` of `${...}`
        if ch == "`" or (ch == "}" and tpl_brace_stack and tpl_brace_stack[-1] == 0):
            if ch == "}":
                tpl_brace_stack.pop()
            start_line = line
            j = i + 1
            while j < n:
                c = source[j]
                if c == "\\":
                    if j + 1 < n and source[j + 1] == "\n":
                        line += 1
                    j += 2
                    continue
                if c == "`":
                    decoded = _decode_js_escapes(source[i + 1:j])
                    tokens.append(_Tok("tpl", decoded, start_line))
                    i = j + 1
                    break
                if c == "$" and j + 1 < n and source[j + 1] == "{":
                    decoded = _decode_js_escapes(source[i + 1:j])
                    tokens.append(_Tok("tpl", decoded, start_line))
                    tpl_brace_stack.append(0)
                    i = j + 2
                    break
                if c == "\n":
                    line += 1
                j += 1
            else:
                decoded = _decode_js_escapes(source[i + 1:n])
                tokens.append(_Tok("tpl", decoded, start_line))
                i = n
            continue

        # Track brace depth inside active template interpolation
        if ch == "{" and tpl_brace_stack:
            tpl_brace_stack[-1] += 1
            tokens.append(_Tok("punct", "{", line))
            i += 1
            continue
        if ch == "}" and tpl_brace_stack:
            tpl_brace_stack[-1] -= 1
            tokens.append(_Tok("punct", "}", line))
            i += 1
            continue

        # Numbers
        if ch.isdigit() or (ch == "." and i + 1 < n and source[i + 1].isdigit()):
            m = _NUM_RE.match(source, i)
            if m:
                raw = m.group(0)
                tokens.append(_Tok("num", raw, line, _parse_js_number(raw), i, m.end()))
                i = m.end()
                continue

        # Identifiers (including #privateField)
        if ch.isalpha() or ch in ("_", "$") or (ch == "#" and i + 1 < n and (source[i + 1].isalpha() or source[i + 1] in ("_", "$"))):
            m = _IDENT_RE.match(source, i)
            if m:
                tokens.append(_Tok("id", m.group(0), line, None, i, m.end()))
                i = m.end()
                continue

        # Multi-character punctuation
        matched_punct = None
        for p in _MULTI_PUNCT:
            if source.startswith(p, i):
                matched_punct = p
                break
        if matched_punct is not None:
            tokens.append(_Tok("punct", matched_punct, line, None, i, i + len(matched_punct)))
            i += len(matched_punct)
            continue

        tokens.append(_Tok("punct", ch, line, None, i, i + 1))
        i += 1

    return tokens


def _unwrap_num_bounds(tokens: list[_Tok], idx: int) -> tuple[int, int]:
    """Return (left_idx, right_idx) outside surrounding parentheses and `as`/`satisfies` casts around tokens[idx]."""
    left = idx
    right = idx
    n = len(tokens)
    changed = True
    while changed:
        changed = False
        while left > 0 and right + 1 < n and tokens[left - 1].text == "(" and tokens[right + 1].text == ")":
            # Only unwrap grouping parens, not call parens `fn(120)`!
            if left >= 2 and tokens[left - 2].kind in ("id", "str") and tokens[left - 2].text not in (
                "return", "case", "throw", "in", "of", "typeof", "void", "delete", "await", "yield",
            ):
                break
            left -= 1
            right += 1
            changed = True
        if right + 2 < n and tokens[right + 1].kind == "id" and tokens[right + 1].text in ("as", "satisfies"):
            j = right + 2
            # Consume simple type tokens like `const`, `number`, `Foo<Bar>`
            depth = 0
            while j < n:
                t = tokens[j].text
                if t in ("<", "(", "[", "{"):
                    depth += 1
                elif t in (">", ")", "]", "}"):
                    if depth == 0:
                        break
                    depth -= 1
                elif depth == 0 and t in (",", ";", "}", ")", "]", "=", ":") or (
                    depth == 0 and tokens[j].kind == "punct" and t in EXPR_CONTINUATION
                ):
                    break
                j += 1
            if j > right + 2:
                right = j - 1
                changed = True
    return left, right


def _is_sole_value(tokens: list[_Tok], left: int, right: int) -> bool:
    """True when the numeric literal at [left..right] is not an operand of a larger expression."""
    if left > 0 and (
        (tokens[left - 1].kind == "punct" and tokens[left - 1].text in ("-", "+", "!", "~"))
        or (tokens[left - 1].kind == "id" and tokens[left - 1].text == "typeof")
    ):
        return False
    if right + 1 < len(tokens):
        nxt = tokens[right + 1]
        if nxt.kind == "punct" and nxt.text in EXPR_CONTINUATION:
            return False
    return True


def _binding_name_for_number(tokens: list[_Tok], idx: int) -> str | None:
    """Mirror `bindingName()` in check-design-tokens.ts for a numeric literal token at `idx`."""
    left, right = _unwrap_num_bounds(tokens, idx)
    if not _is_sole_value(tokens, left, right):
        return None
    if left == 0:
        return None
    prev = tokens[left - 1]

    # Case 1: Assignment / VariableDeclarator / PropertyDefinition / default param (`fooMs = 120`, `fooMs: number = 120`)
    if prev.kind == "punct" and prev.text == "=":
        # Walk back past optional TypeScript type annotation `: Type` before `=`.
        k = left - 2
        if k >= 0:
            # First check direct identifier before `=` (`this.cachedLagMs = 120`, `const FOLD_MS = 120`, `ms = 120`)
            if tokens[k].kind == "id" and tokens[k].text not in DECLARATION_KEYWORDS:
                # Check destructuring defaults FIRST so `{ delayMs: count = 120 }` is not mistaken for a type annotation.
                if _is_destructuring_default(tokens, k):
                    return None
                # Check if there is a `:` type annotation earlier on the same binding, e.g. `const xMs: number = 120`.
                t_name = _binding_before_type_annotation(tokens, k)
                if t_name is not None:
                    return t_name
                return tokens[k].text
            # Otherwise might end in `>` / `]` / `)` / string-literal type annotation, e.g. `const xMs: number | undefined = 120`
            t_name = _binding_before_type_annotation(tokens, k)
            if t_name is not None:
                return t_name
        return None

    # Case 2: Object property init (`{ atMs: 120 }` or `{ "durationMs": 120 }`)
    if prev.kind == "punct" and prev.text == ":":
        if left >= 2:
            key_tok = tokens[left - 2]
            if key_tok.kind in ("id", "str") and key_tok.text not in DECLARATION_KEYWORDS:
                # Ensure this is an object property `{ key: 120 }` or `, key: 120`, NOT a ternary `c ? atMs : 120`
                # and NOT a TS type literal (`type X = { atMs: 120 }`, `interface X { atMs: 120 }`).
                if left >= 3 and tokens[left - 3].text in ("{", ","):
                    if not _in_ts_type_context(tokens, left - 3):
                        return key_tok.text
        return None

    # Case 3: `expect(<subject>).toBe(180)` (or toEqual / toBeCloseTo / toBeLessThanOrEqual / toBeGreaterThanOrEqual)
    if prev.kind == "punct" and prev.text == "(":
        if left >= 4 and tokens[left - 2].kind == "id" and tokens[left - 2].text in EXPECT_MATCHERS:
            if tokens[left - 3].kind == "punct" and tokens[left - 3].text == ".":
                close_expect = left - 4
                # Handle `expect(x).not.toBe(...)`? Note check-design-tokens.ts only checks direct `expect(x).toBe(180)`.
                if close_expect >= 2 and tokens[close_expect].text == ")":
                    # Find matching `(` of `expect(...)`
                    depth = 1
                    p = close_expect - 1
                    while p >= 0 and depth > 0:
                        if tokens[p].text == ")":
                            depth += 1
                        elif tokens[p].text == "(":
                            depth -= 1
                        p -= 1
                    open_expect = p + 1
                    if open_expect >= 1 and tokens[open_expect - 1].kind == "id" and tokens[open_expect - 1].text == "expect":
                        # Subject is tokens[open_expect + 1 : close_expect] (up to top-level `,` if any)
                        subj = tokens[open_expect + 1:close_expect]
                        return _expect_subject_name(subj)
        return None

    return None


def _is_destructuring_default(tokens: list[_Tok], ident_idx: int) -> bool:
    """True when `ident_idx` is a destructuring default inside `{ a = 1, chunkMs = 120 }` or `[chunkMs = 120]`.
    Does not match `const a = 1, chunkMs = 120` (comma-separated VariableDeclarator) or `fn(a = 1, chunkMs = 120)`."""
    if ident_idx == 0:
        return False
    before = tokens[ident_idx - 1].text
    if before not in ("{", "[", ",", ":"):
        return False
    # Walk backward to the enclosing opener (`{`, `[`, or `(`) at depth 0.
    depth = 0
    j = ident_idx - 1
    steps = 0
    while j >= 0 and steps < 128:
        t = tokens[j].text
        if t in ("}", "]", ")"):
            depth += 1
        elif t in ("{", "[", "("):
            if depth == 0:
                if t == "(":
                    return False  # Direct function parameter default: `fn(chunkMs = 120)` IS flagged
                if t == "[":
                    return True
                # For `{`: destructuring pattern `{ a = 1 }` vs block statement `{ xMs = 120 }` vs class body `class C { xMs = 120 }`.
                # Inside a block or class body, statements end with `;` or follow `)` / `class Name`.
                # Inside destructuring, `{` follows `(`, `,`, `const`, `let`, `var`, `:`, or `=` and items are comma-separated.
                if j >= 1 and tokens[j - 1].text in ("(", "[", ",", "const", "let", "var", ":", "="):
                    return True
                return False
            depth -= 1
        elif depth == 0 and t == ";":
            return False
        j -= 1
        steps += 1
    return False


_BINDING_MODIFIERS = frozenset({
    "const", "let", "var", "public", "private", "protected", "readonly",
    "static", "override", "accessor", "declare",
})


def _find_enclosing_opener(tokens: list[_Tok], from_idx: int, max_steps: int = 128) -> int | None:
    """Return index of the nearest enclosing `{`, `(`, `[`, or `<` at depth 0 strictly before `from_idx`."""
    depth_paren = 0
    depth_brack = 0
    depth_brace = 0
    depth_angle = 0
    j = from_idx - 1
    steps = 0
    while j >= 0 and steps < max_steps:
        t = tokens[j].text
        if t == ")":
            depth_paren += 1
        elif t == "(":
            if depth_paren == 0 and depth_brack == 0 and depth_brace == 0:
                return j
            if depth_paren > 0:
                depth_paren -= 1
        elif t == "]":
            depth_brack += 1
        elif t == "[":
            if depth_paren == 0 and depth_brack == 0 and depth_brace == 0:
                return j
            if depth_brack > 0:
                depth_brack -= 1
        elif t == "}":
            depth_brace += 1
        elif t == "{":
            if depth_paren == 0 and depth_brack == 0 and depth_brace == 0:
                return j
            if depth_brace > 0:
                depth_brace -= 1
        elif t == ">":
            depth_angle += 1
        elif t == "<":
            if depth_angle == 0 and depth_paren == 0 and depth_brack == 0 and depth_brace == 0:
                # Only treat `<` as generic opener when preceded by an identifier (e.g. `Record<string, ...>`).
                if j >= 1 and tokens[j - 1].kind == "id" and tokens[j - 1].text not in DECLARATION_KEYWORDS:
                    return j
            elif depth_angle > 0:
                depth_angle -= 1
        j -= 1
        steps += 1
    return None


def _is_keyword_header_brace(tokens: list[_Tok], brace_idx: int, keyword: str) -> bool:
    """True when `{` at `brace_idx` opens a `<keyword> Name[<...>] [extends ...] {` block."""
    depth = 0
    j = brace_idx - 1
    steps = 0
    while j >= 0 and steps < 64:
        tok = tokens[j]
        t = tok.text
        if t in (")", "]", "}", ">"):
            depth += 1
        elif t in ("(", "[", "{", "<"):
            if depth == 0:
                return False
            depth -= 1
        elif depth == 0:
            if tok.kind == "id" and t == keyword:
                return not (j >= 1 and tokens[j - 1].text in (".", "?."))
            if t in (";", "=", "=>"):
                return False
        j -= 1
        steps += 1
    return False


def _has_valid_type_annotation_introducer(tokens: list[_Tok], cand: int) -> bool:
    """True when `cand` is a valid TS typed binding (`const/let/var`, parameter, or class field), not `case` or a label."""
    if cand == 0:
        return False
    prev = tokens[cand - 1]
    if prev.text == "case":
        return False
    if prev.text in _BINDING_MODIFIERS or prev.text == "(":
        return True
    if prev.text == ",":
        opener = _find_enclosing_opener(tokens, cand)
        if opener is not None and tokens[opener].text == "(":
            return True
        # Multi-declarator: `const a = 1, durationMs: number = 120`
        depth = 0
        j = cand - 1
        steps = 0
        while j >= 0 and steps < 128:
            t = tokens[j].text
            if t in (")", "]", "}", ">"):
                depth += 1
            elif t in ("(", "[", "{", "<"):
                if depth == 0:
                    return False
                depth -= 1
            elif depth == 0:
                if t in ("const", "let", "var"):
                    return True
                if t == ";":
                    return False
            j -= 1
            steps += 1
        return False
    # Class property without visibility modifier: `class C { durationMs: number = 120; }`
    opener = _find_enclosing_opener(tokens, cand)
    if opener is not None and tokens[opener].text == "{":
        return _is_keyword_header_brace(tokens, opener, "class")
    return False


def _binding_before_type_annotation(tokens: list[_Tok], k: int) -> str | None:
    """If tokens[..=k] ends with `<binding>[?!] : <type>` in a valid TS binding context, return `<binding>`."""
    depth = 0
    j = k
    steps = 0
    while j >= 0 and steps < 64:
        t = tokens[j].text
        if t in (")", "]", "}", ">"):
            depth += 1
        elif t in ("(", "[", "{", "<"):
            if depth == 0:
                return None
            depth -= 1
        elif depth == 0:
            if t == ":":
                cand = j - 1
                if cand >= 0 and tokens[cand].text in ("?", "!"):
                    cand -= 1
                if (
                    cand >= 0
                    and tokens[cand].kind == "id"
                    and tokens[cand].text not in DECLARATION_KEYWORDS
                    and _has_valid_type_annotation_introducer(tokens, cand)
                ):
                    return tokens[cand].text
                return None
            if t in (";", "=", ","):
                return None
        j -= 1
        steps += 1
    return None


def _is_ternary_before_paren(tokens: list[_Tok], close_paren_idx: int) -> bool:
    """True if `)` at `close_paren_idx` belongs to a ternary truthy branch `cond ? expr() : { ... }`."""
    depth = 1
    p = close_paren_idx - 1
    while p >= 0 and depth > 0:
        t = tokens[p].text
        if t == ")":
            depth += 1
        elif t == "(":
            depth -= 1
        p -= 1
    open_paren = p + 1
    if open_paren <= 0:
        return False
    d = 0
    j = open_paren - 1
    steps = 0
    while j >= 0 and steps < 64:
        t = tokens[j].text
        if t in (")", "]", "}"):
            d += 1
        elif t in ("(", "[", "{"):
            if d == 0:
                return False
            d -= 1
        elif d == 0:
            if t == "?":
                return True
            if t in (";", "=", "=>", "return", "function", "class", "interface", "type"):
                return False
        j -= 1
        steps += 1
    return False


def _brace_is_ts_type(tokens: list[_Tok], brace_idx: int, recursion_depth: int = 0) -> bool:
    """True when `{` at `brace_idx` opens a TypeScript type literal / interface, not a runtime object literal."""
    if brace_idx <= 0 or recursion_depth > 8:
        return False
    prev = tokens[brace_idx - 1].text
    # Generic type argument: `Readonly<{ durationMs: 120 }>`
    if prev == "<":
        return True
    # Type assertion / intersection / union: `x as { ... }`, `type X = A & { ... }`, `A | { ... }`
    if prev in ("as", "satisfies", "&", "|"):
        return True
    # Subsequent generic type argument: `Record<string, { durationMs: 120 }>`
    if prev == ",":
        opener = _find_enclosing_opener(tokens, brace_idx)
        if opener is not None and tokens[opener].text == "<":
            return True
        return False
    # Type alias or default generic type param: `type Config = { ... }`, `type Foo<T> = { ... }`, `type F<T = { ... }>`
    if prev == "=":
        k = brace_idx - 2
        if k >= 0 and tokens[k].text == ">":
            depth = 1
            k -= 1
            while k >= 0 and depth > 0:
                if tokens[k].text == ">":
                    depth += 1
                elif tokens[k].text == "<":
                    depth -= 1
                k -= 1
        if k >= 1 and tokens[k].kind == "id" and tokens[k - 1].text == "type":
            return True
        opener = _find_enclosing_opener(tokens, brace_idx)
        if opener is not None and tokens[opener].text == "<":
            return True
        return False
    # Colon before `{`: return type, variable/param/class-field type annotation, or nested type property
    if prev == ":":
        if brace_idx >= 2 and tokens[brace_idx - 2].text == ")":
            # `function f(): { durationMs: 120 }` vs ternary `cond ? fn() : { atMs: 120 }`
            return not _is_ternary_before_paren(tokens, brace_idx - 2)
        id_idx = brace_idx - 2
        if id_idx >= 0 and tokens[id_idx].text in ("?", "!"):
            id_idx -= 1
        if id_idx >= 0 and tokens[id_idx].kind in ("id", "str"):
            if id_idx >= 1 and tokens[id_idx - 1].text in _BINDING_MODIFIERS:
                return True
            if id_idx >= 1 and tokens[id_idx - 1].text == "(":
                return True
            if id_idx >= 1 and tokens[id_idx - 1].text in ("{", ",", ";"):
                opener = _find_enclosing_opener(tokens, id_idx)
                if opener is None:
                    return False
                if tokens[opener].text == "(":
                    return True
                if tokens[opener].text == "{":
                    if _is_keyword_header_brace(tokens, opener, "class"):
                        return True
                    return _brace_is_ts_type(tokens, opener, recursion_depth + 1)
        return False
    # Interface body: `interface A { ... }`, `interface B extends A { ... }`
    if _is_keyword_header_brace(tokens, brace_idx, "interface"):
        return True
    return False


def _in_ts_type_context(tokens: list[_Tok], brace_or_comma_idx: int) -> bool:
    """True if the enclosing `{` opens a TypeScript type literal or interface rather than a runtime object literal."""
    depth = 0
    j = brace_or_comma_idx
    steps = 0
    while j >= 0 and steps < 128:
        t = tokens[j].text
        if t == "}":
            depth += 1
        elif t == "{":
            if depth == 0:
                return _brace_is_ts_type(tokens, j)
            depth -= 1
        j -= 1
        steps += 1
    return False


_EXPECT_DISALLOWED_KEYWORDS = frozenset({
    "in", "instanceof", "typeof", "void", "delete", "await", "yield", "return", "throw", "case",
})


def _expect_subject_name(subj: list[_Tok]) -> str | None:
    if not subj:
        return None
    # Slice to first argument only (up to top-level `,`, e.g. `expect(x.durationMs, "msg").toBe(180)`).
    arg0: list[_Tok] = []
    depth = 0
    for tok in subj:
        if tok.text in ("(", "[", "{"):
            depth += 1
        elif tok.text in (")", "]", "}"):
            depth = max(0, depth - 1)
        elif tok.text == "," and depth == 0:
            break
        arg0.append(tok)
    if not arg0:
        return None

    # Unwrap outer grouping parens, trailing `!`, and top-level `as`/`satisfies` casts (mirroring unwrapChain).
    changed = True
    while changed and arg0:
        changed = False
        while arg0 and arg0[-1].text == "!":
            arg0.pop()
            changed = True
        if len(arg0) >= 2 and arg0[0].text == "(" and arg0[-1].text == ")":
            d = 0
            matches_end = True
            for idx_p, tok in enumerate(arg0):
                if tok.text == "(":
                    d += 1
                elif tok.text == ")":
                    d -= 1
                    if d == 0 and idx_p < len(arg0) - 1:
                        matches_end = False
                        break
            if matches_end and d == 0:
                arg0 = arg0[1:-1]
                changed = True
        d = 0
        for idx_c, tok in enumerate(arg0):
            if tok.text in ("(", "[", "{"):
                d += 1
            elif tok.text in (")", "]", "}"):
                d = max(0, d - 1)
            elif d == 0 and tok.kind == "id" and tok.text in ("as", "satisfies"):
                arg0 = arg0[:idx_c]
                changed = True
                break

    if not arg0:
        return None
    last = arg0[-1]
    if last.kind != "id" or last.text in _EXPECT_DISALLOWED_KEYWORDS:
        return None
    if len(arg0) == 1:
        return last.text
    if len(arg0) < 3 or arg0[-2].text not in (".", "?."):
        return None
    # Verify the whole subject is a single member-access/postfix chain with no top-level binary/unary/ternary ops
    # (so `expect(a.end - b.startMs).toBe(120)` is NOT flagged, while `expect(getFoo(a - b).durationMs).toBe(180)` IS).
    d = 0
    for tok in arg0[:-2]:
        if tok.text in ("(", "["):
            d += 1
            continue
        if tok.text in (")", "]"):
            if d == 0:
                return None
            d -= 1
            continue
        if d > 0:
            continue
        if tok.kind == "id":
            if tok.text in _EXPECT_DISALLOWED_KEYWORDS:
                return None
        elif tok.kind == "punct":
            if tok.text not in (".", "?.", "!"):
                return None
        else:
            return None
    if d != 0:
        return None
    return last.text


def _is_allowed_line(lines: list[str], line_no: int) -> bool:
    idx = line_no - 1
    if 0 <= idx < len(lines) and MOTION_ALLOW.search(lines[idx]):
        return True
    if 0 <= idx - 1 < len(lines) and MOTION_ALLOW.search(lines[idx - 1]):
        return True
    return False


def _jsx_text_motion_at(
    source: str,
    tokens: list[_Tok],
    i: int,
    lines: list[str],
    scale: MotionScale,
) -> str | None:
    """Detect motion-scale time literals in JSXText (e.g. `<p>waits 180 ms</p>` or `<span>120ms</span>`)."""
    tok = tokens[i]
    if tok.kind != "num" or tok.num is None or i + 1 >= len(tokens):
        return None
    nxt = tokens[i + 1]
    if nxt.kind != "id" or nxt.text not in ("ms", "s") or nxt.line != tok.line:
        return None
    gap = source[tok.end:nxt.start]
    if gap not in ("", " "):
        return None
    if tok.start > 0 and source[tok.start - 1] in ".-$_" or (tok.start > 0 and source[tok.start - 1].isalnum()):
        return None
    ms = tok.num * (1000.0 if nxt.text == "s" else 1.0)
    if round(ms, 3) not in scale.ms:
        return None
    raw_span = source[tok.start:nxt.end]
    # Respect `var(--cmux-{motion,ease,spinner}-*, <fallback>)` in JSXText just like string literals.
    line_start = source.rfind("\n", 0, tok.start) + 1
    line_end = source.find("\n", nxt.end)
    line_text = source[line_start:] if line_end == -1 else source[line_start:line_end]
    col_start = tok.start - line_start
    col_end = nxt.end - line_start
    for fb in SCALE_FALLBACK.finditer(line_text):
        if fb.start() <= col_start and col_end <= fb.end():
            return None
    return raw_span


def scan_script_motion_literals(rel: str, source: str, scale: MotionScale) -> list[MotionFinding]:
    """Return every `motion-literal` finding in one TS/TSX file, mirroring `scriptMotionFindings()`."""
    if not _may_have_script_motion(source, scale):
        return []
    tokens = _tokenize_ts(source)
    lines = source.splitlines()
    is_tsx = rel.endswith(".tsx")
    findings: list[MotionFinding] = []
    for i, tok in enumerate(tokens):
        if tok.kind in ("str", "tpl"):
            for value in motion_literals_in_text(tok.text, scale):
                if not _is_allowed_line(lines, tok.line):
                    findings.append(MotionFinding(file=rel, line=tok.line, property="string", value=value))
        elif tok.kind == "num" and tok.num is not None:
            if is_tsx:
                jsx_val = _jsx_text_motion_at(source, tokens, i, lines, scale)
                if jsx_val is not None:
                    if not _is_allowed_line(lines, tok.line):
                        findings.append(MotionFinding(file=rel, line=tok.line, property="string", value=jsx_val))
                    continue
            if tok.num in scale.ms:
                name = _binding_name_for_number(tokens, i)
                if name and MS_NAME.search(name):
                    if not _is_allowed_line(lines, tok.line):
                        findings.append(
                            MotionFinding(file=rel, line=tok.line, property="number", value=_fmt_num(tok.num))
                        )
        elif (
            is_tsx
            and tok.kind == "id"
            and tok.text == "cubic"
            and i + 3 < len(tokens)
            and tokens[i + 1].text == "-"
            and tokens[i + 2].text == "bezier"
            and tokens[i + 3].text == "("
        ):
            m = scale.curve.match(source, tok.start)
            if m and not _is_allowed_line(lines, tok.line):
                findings.append(
                    MotionFinding(file=rel, line=tok.line, property="string", value=re.sub(r"\s+", " ", m.group(0)))
                )
    return findings


def diff_script_motion_literals(
    rel: str,
    head_source: str,
    base_source: str | None,
    scale: MotionScale,
) -> list[MotionFinding]:
    """Return findings present in `head_source` beyond the counts already present in `base_source`."""
    head_found = scan_script_motion_literals(rel, head_source, scale)
    if not head_found or not base_source:
        return head_found
    base_counts: dict[tuple[str, str, str], int] = {}
    for item in scan_script_motion_literals(rel, base_source, scale):
        k = item.key()
        base_counts[k] = base_counts.get(k, 0) + 1
    added: list[MotionFinding] = []
    for item in head_found:
        k = item.key()
        if base_counts.get(k, 0) > 0:
            base_counts[k] -= 1
        else:
            added.append(item)
    return added
