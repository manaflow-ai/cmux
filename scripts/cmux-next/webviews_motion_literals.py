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
    data = json.loads(text)
    ms_values: set[float] = set()
    for step in data.get("steps", ()):
        if isinstance(step, dict) and isinstance(step.get("ms"), (int, float)):
            ms_values.add(float(step["ms"]))
    for key in ("settle", "send"):
        section = data.get(key)
        if isinstance(section, dict) and isinstance(section.get("ms"), (int, float)):
            ms_values.add(float(section["ms"]))
    curves: list[tuple[float, ...]] = []
    for raw_curve in (
        data.get("easeOut"),
        (data.get("settle") or {}).get("bezier"),
        (data.get("send") or {}).get("ease"),
    ):
        if isinstance(raw_curve, list) and raw_curve:
            curves.append(tuple(float(x) for x in raw_curve))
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
    kind: str  # "id", "num", "str", "tpl", "punct"
    text: str
    line: int
    num: float | None = None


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
            if prev_allows_regex():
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
                    tokens.append(_Tok("regex", source[i:j], line))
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
                tokens.append(_Tok("num", raw, line, _parse_js_number(raw)))
                i = m.end()
                continue

        # Identifiers (including #privateField)
        if ch.isalpha() or ch in ("_", "$") or (ch == "#" and i + 1 < n and (source[i + 1].isalpha() or source[i + 1] in ("_", "$"))):
            m = _IDENT_RE.match(source, i)
            if m:
                tokens.append(_Tok("id", m.group(0), line))
                i = m.end()
                continue

        # Multi-character punctuation
        matched_punct = None
        for p in _MULTI_PUNCT:
            if source.startswith(p, i):
                matched_punct = p
                break
        if matched_punct is not None:
            tokens.append(_Tok("punct", matched_punct, line))
            i += len(matched_punct)
            continue

        tokens.append(_Tok("punct", ch, line))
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
    if left > 0 and tokens[left - 1].kind == "punct" and tokens[left - 1].text in ("-", "+", "!", "~", "typeof"):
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
                # Guard against `a[xMs] = 120` (computed member expression -> not bound to xMs)
                if k + 1 < left - 1 and tokens[k + 1].text == "]":
                    return None
                # Check if there is a `:` type annotation earlier on the same binding, e.g. `xMs: number = 120`
                # Here tokens[k] would be `number`, so walk back over type annotation if preceded by `:`.
                t_name = _binding_before_type_annotation(tokens, k)
                if t_name is not None:
                    return t_name
                # Match check-design-tokens.ts: object destructuring defaults `{ chunkMs = 120 }` are not flagged.
                if _is_destructuring_default(tokens, k):
                    return None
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
                if j >= 1 and tokens[j - 1].text in ("(", ",", "const", "let", "var", ":", "="):
                    return True
                return False
            depth -= 1
        elif depth == 0 and t == ";":
            return False
        j -= 1
        steps += 1
    return False


def _binding_before_type_annotation(tokens: list[_Tok], k: int) -> str | None:
    """If tokens[..=k] ends with `<ident>[?] : <type>`, return `<ident>`."""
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
                # Preceding token should be `<ident>` or `<ident> ?`
                cand = j - 1
                if cand >= 0 and tokens[cand].text == "?":
                    cand -= 1
                if cand >= 0 and tokens[cand].kind == "id" and tokens[cand].text not in DECLARATION_KEYWORDS:
                    return tokens[cand].text
                return None
            if t in (";", "=", ","):
                return None
        j -= 1
        steps += 1
    return None


def _in_ts_type_context(tokens: list[_Tok], brace_or_comma_idx: int) -> bool:
    """Heuristic: true if the enclosing `{` immediately follows `interface Name`, `type Name =`, or `: `."""
    depth = 0
    j = brace_or_comma_idx
    steps = 0
    while j >= 0 and steps < 128:
        t = tokens[j].text
        if t == "}":
            depth += 1
        elif t == "{":
            if depth == 0:
                if j >= 1 and tokens[j - 1].text == ":":
                    # `foo: { atMs: 120 }` could be a nested object value OR a type annotation `const x: { atMs: 120 } = ...`.
                    # Check if a `type`/`interface` keyword or `const/let/var <id>:` precedes it.
                    if j >= 3 and tokens[j - 2].kind == "id" and tokens[j - 3].text in ("const", "let", "var", "(", ","):
                        return True
                    return False
                if j >= 2 and tokens[j - 1].text == "=" and j >= 4 and tokens[j - 3].text == "type":
                    return True
                if j >= 2 and tokens[j - 2].text == "interface":
                    return True
                return False
            depth -= 1
        j -= 1
        steps += 1
    return False


def _expect_subject_name(subj: list[_Tok]) -> str | None:
    if not subj:
        return None
    # Strip trailing non-null `!` or wrapping parens
    end = len(subj)
    while end > 0 and subj[end - 1].text == "!":
        end -= 1
    if end == 0:
        return None
    last = subj[end - 1]
    if last.kind != "id":
        return None
    if end == 1:
        return last.text
    if end >= 2 and subj[end - 2].text in (".", "?."):
        return last.text
    return None


def _is_allowed_line(lines: list[str], line_no: int) -> bool:
    idx = line_no - 1
    if 0 <= idx < len(lines) and MOTION_ALLOW.search(lines[idx]):
        return True
    if 0 <= idx - 1 < len(lines) and MOTION_ALLOW.search(lines[idx - 1]):
        return True
    return False


def scan_script_motion_literals(rel: str, source: str, scale: MotionScale) -> list[MotionFinding]:
    """Return every `motion-literal` finding in one TS/TSX file, mirroring `scriptMotionFindings()`."""
    if not _may_have_script_motion(source, scale):
        return []
    tokens = _tokenize_ts(source)
    lines = source.splitlines()
    findings: list[MotionFinding] = []
    for i, tok in enumerate(tokens):
        if tok.kind in ("str", "tpl"):
            for value in motion_literals_in_text(tok.text, scale):
                if not _is_allowed_line(lines, tok.line):
                    findings.append(MotionFinding(file=rel, line=tok.line, property="string", value=value))
        elif tok.kind == "num" and tok.num is not None and tok.num in scale.ms:
            name = _binding_name_for_number(tokens, i)
            if name and MS_NAME.search(name):
                if not _is_allowed_line(lines, tok.line):
                    findings.append(
                        MotionFinding(file=rel, line=tok.line, property="number", value=_fmt_num(tok.num))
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
