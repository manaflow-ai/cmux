#!/usr/bin/env python3
"""Every animation of cmux NEXT, its duration and whether it reads the shared motion tokens.

Leo, 2026-11-10: "Like the slow animations, ugly, incoherent UI ... we need to be holding ourselves to high
standards." This module is the inventory behind two tools:

  scripts/cmux-next/motion-coverage.py     the nightly figure: tokened animations / all animations, per surface
  scripts/cmux-next/check-motion-tokens.py the lint: no new raw animation duration, no new raw colour outside
                                           the token files (a shrink-only baseline holds today's hits)

It reads source, no browser and no build, so it runs on any host in about a second.

Surfaces (SURFACES):
  native     Packages/macOS/CmuxNext/Sources. A site is a call into a Motion gate (`Motion.<category>.animate`,
             `.set`, `.animation(...)`, `gate.springAnimation()` ...: tokened, the gate's API takes only tokens)
             or a raw animation check-motion.sh lets through with `motion: allow` (untokened). The token
             definitions are Sources/CmuxNextDesignTokens/Motion (MotionTunables) and Sources/CmuxNextDesign/Motion.
  webviews   webviews/src (tests, galleries and generated files are not the app). A site is one layer of a CSS
             `transition` or `animation` (in a stylesheet or a script's string), a `transition-duration` or
             `animation-duration` item, a Tailwind `duration-N` class, or a Web Animations `.animate()` duration.
             Tokened: it resolves to `--cmux-motion-<step>`, a `--cmux-*-period` loop, or a script's `MOTION_*`
             constant, directly or through a page alias (`--agent-motion-in: var(--cmux-motion-micro)`).
  apps       first-party-apps/*/web-src and the acpmux web page (cmux-tui/crates/acpmux/web), read like webviews.
  rust       the spec's design-tokens.json `motion` (cmux-motion reads it at build time): token definitions only.

A duration is slow when it is a state change (not a loop, a spinner, a breath, a progress fill or a hover-intent
wait) that ends later than SLOW_MS. Off-scale means not 0 and not a step of schemas/motion-scale/motion-scale.json.
"""
from __future__ import annotations

import json
import math
import multiprocessing
import os
import re
import sys
import threading
from dataclasses import asdict, dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent

SLOW_MS = 200
LOOP_MIN_MS = 600

NATIVE_SOURCES = "Packages/macOS/CmuxNext/Sources"
NATIVE_TOKEN_DIRS = (f"{NATIVE_SOURCES}/CmuxNextDesign/Motion/", f"{NATIVE_SOURCES}/CmuxNextDesignTokens/Motion/")
WEB_TREES = {
    "webviews": ("webviews/src",),
    "apps": ("first-party-apps", "cmux-tui/crates/acpmux/web"),
}
WEB_SKIP_DIRS = {"gallery", "generated", "node_modules", "dist", "web", "test", "tests", "preview", "fixtures"}
# acpmux/web is a page root, not a build output.
WEB_KEEP_ROOTS = {"cmux-tui/crates/acpmux/web"}
WEB_SUFFIXES = (".css", ".ts", ".tsx", ".html")
WEB_SKIP_FILE = re.compile(r"\.(test|spec|gallery|experiment|stories)\.[^.]+$|\.d\.ts$|\.generated\.[^.]+$")
DESIGN_TOKENS = "plans/cmux-next/spec-proposals/visuals/design-tokens.json"
SCALE_JSON = "schemas/motion-scale/motion-scale.json"

# The places that define motion tokens: a duration there is the token itself.
WEB_MOTION_TOKEN_FILES = ("webviews/src/pages/shared/desktop.css", "webviews/src/motion/")

ALLOW = re.compile(r"motion(?::\s*allow|-allow:)\s*\S")


def load_scale(root: Path) -> dict:
    data = json.loads((root / SCALE_JSON).read_text())
    steps = {step["name"]: step["ms"] for step in data["steps"]}
    steps["send"] = data["send"]["ms"]
    steps["settle"] = data["settle"]["ms"]
    return {"steps": steps, "on_scale": {0, *steps.values()}, "spinner": data["spinner"]["ms"]}


@dataclass
class Site:
    surface: str
    file: str
    line: int
    text: str
    tokened: bool
    ms: float | None = None
    loop: bool = False  # a loop (spinner, breath, shimmer) or a hover-intent ramp: not a state change
    allowed: bool = False
    token: str | None = None
    kind: str = "site"  # "site" (an animation) or "def" (a token or constant that holds a duration)
    literal: bool = False  # a time typed as a literal here (not through a variable)

    @property
    def slow(self) -> bool:
        return self.ms is not None and self.ms > SLOW_MS and not self.loop


# --- Lexing helpers ----------------------------------------------------------------------------------------------

_SCRIPT_LEX = re.compile(r"""("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)|(/\*[\s\S]*?\*/|(?<!:)//[^\n]*)""")
_CSS_COMMENT = re.compile(r"/\*[\s\S]*?\*/")
_NOT_NL_RE = re.compile(r"[^\n]")
_CSS_VAR_HINT = re.compile(r"--[\w-]")
_CSS_VAR_HINT_B = re.compile(rb"--[A-Za-z0-9_\-\x80-\xff]")
_CSS_VAR_DECL_HINT_B = re.compile(rb"--[A-Za-z0-9_\-\x80-\xff]+[ \t\r\n]*:")
_SCRIPT_VAR_DECL_HINT_B = re.compile(rb"""--[A-Za-z0-9_\-\x80-\xff]+["']?[ \t\r\n]*[:=,]""")


def _blank(match: re.Match) -> str:
    s = match.group(0)
    return " " * len(s) if "\n" not in s else _NOT_NL_RE.sub(" ", s)


def _blank_script_match(m: re.Match) -> str:
    if m.group(1):
        return m.group(0)
    s = m.group(0)
    return " " * len(s) if "\n" not in s else _NOT_NL_RE.sub(" ", s)


def blank_comments(text: str, script: bool) -> str:
    """Comments blanked with spaces, newlines kept. Scripts: // and /* */ outside strings; CSS: /* */."""
    if not script:
        return _CSS_COMMENT.sub(_blank, text) if "/*" in text else text
    if "//" not in text and "/*" not in text:
        return text
    return _SCRIPT_LEX.sub(_blank_script_match, text)


TOKEN_EXPR = re.compile(r"\bMOTION_[A-Z_]+|\bSPINNER_PERIOD_MS\b|\bmotionMs\(|\bfoldMs\(|--cmux-motion-")


def substitute_js(text: str) -> str:
    """Each `${...}` of a template as var(--jstok) (it reads a motion token) or var(--js), lines kept."""
    def repl(match: re.Match) -> str:
        expr = match.group(1)
        marker = "var(--jstok)" if TOKEN_EXPR.search(expr) else "var(--js)"
        return marker + "\n" * expr.count("\n")
    return re.sub(r"\$\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}", repl, text)


def split_top(value: str, sep: str) -> list[str]:
    parts, depth, start = [], 0, 0
    for i, ch in enumerate(value):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif depth == 0 and (ch == sep or (sep == " " and ch.isspace())):
            parts.append(value[start:i])
            start = i + 1
    parts.append(value[start:])
    return [p.strip() for p in parts if p.strip()]


TIME = re.compile(r"^(-?\d*\.?\d+)(ms|s)$", re.I)


def literal_ms(token: str) -> float | None:
    m = TIME.match(token.strip())
    if not m:
        return None
    return float(m.group(1)) * (1000 if m.group(2).lower() == "s" else 1)


VAR = re.compile(r"^var\(\s*(--[\w-]+)\s*(?:,([\s\S]*))?\)$")
DURATION_NAME = re.compile(r"motion|duration|period|fade|speed|-(?:in|out|open|close|hover|focus|move)\b", re.I)
NOT_DURATION_NAME = re.compile(r"ease|curve|spring|timing|bezier", re.I)
WAIT_NAME = re.compile(r"delay|intent|hold|dwell|wait|grace|timeout", re.I)
LOOP_NAME = re.compile(r"period|loop|spin|breath|pulse|shimmer|sweep|cycle|drift|wiggle", re.I)


def is_time_token(token: str) -> bool:
    if literal_ms(token) is not None:
        return True
    if token in ("var(--js)", "var(--jstok)") or re.match(r"^var\(--js(?:tok)?\)m?s$", token):
        return True
    if token.startswith("calc("):
        return bool(re.search(r"\d(?:ms|s)\b|var\(", token))
    m = VAR.match(token)
    if not m:
        return False
    if m.group(2) and m.group(2).strip():
        return is_time_token(m.group(2).strip())
    return bool(DURATION_NAME.search(m.group(1)) and not NOT_DURATION_NAME.search(m.group(1)))


@dataclass
class Resolved:
    tokened: bool
    ms: float | None
    token: str | None = None
    raw_literal: bool = False  # a literal time is typed here (not through a variable)


_JSTOK_RE = re.compile(r"^var\(--jstok\)m?s$")
_JS_RE = re.compile(r"^var\(--js\)m?s$")
_CMUX_MOTION_STEP_RE = re.compile(r"^--cmux-motion-([\w-]+)$")
_CMUX_PERIOD_RE = re.compile(r"^--cmux-[\w-]*period$")
_CALC_PARTS_RE = re.compile(r"var\([^()]*(?:\([^()]*\)[^()]*)*\)|-?\d*\.?\d+(?:ms|s)?|[*/+-]")


class WebDefs:
    """Every custom property definition across the scanned pages: name -> values."""

    def __init__(self, scale: dict):
        self.scale = scale
        self.defs: dict[str, list[str]] = {}
        # token -> (Resolved, visited var names); reusable at any depth when visited is disjoint from `seen`.
        self._cache: dict[str, tuple[Resolved, frozenset]] = {}
        self._active_deps: list[set[str]] = []
        self._active_cycled: list[bool] = []

    def add(self, name: str, value: str) -> None:
        self.defs.setdefault(name, []).append(value.strip())
        if self._cache:
            self._cache.clear()

    def resolve(self, token: str, seen: frozenset = frozenset()) -> Resolved:
        token = token.strip()
        cached = self._cache.get(token)
        if cached is not None:
            res, deps = cached
            if not seen or deps.isdisjoint(seen):
                if self._active_deps:
                    self._active_deps[-1].update(deps)
                return res
        deps_here: set[str] = set()
        self._active_deps.append(deps_here)
        self._active_cycled.append(False)
        try:
            res = self._resolve_uncached(token, seen)
        finally:
            cycled = self._active_cycled.pop()
            self._active_deps.pop()
        if self._active_deps:
            self._active_deps[-1].update(deps_here)
            if cycled:
                self._active_cycled[-1] = True
        if not cycled:
            self._cache[token] = (res, frozenset(deps_here))
        return res

    def _resolve_uncached(self, token: str, seen: frozenset) -> Resolved:
        ms = literal_ms(token)
        if ms is not None:
            return Resolved(False, ms, raw_literal=True)
        if token in ("var(--jstok)",) or _JSTOK_RE.match(token):
            return Resolved(True, None, "script token")
        if token == "var(--js)" or _JS_RE.match(token):
            return Resolved(False, None)
        if token.startswith("calc("):
            return self.resolve_calc(token, seen)
        m = VAR.match(token)
        if not m:
            return Resolved(False, None)
        name, fallback = m.group(1), (m.group(2) or "").strip() or None
        step = _CMUX_MOTION_STEP_RE.match(name)
        if step:
            return Resolved(True, self.scale["steps"].get(step.group(1)), name)
        if _CMUX_PERIOD_RE.match(name):
            return Resolved(True, self.scale["spinner"] if "spinner" in name else literal_ms(fallback or ""), name)
        if name in self.defs:
            if name in seen:
                if self._active_cycled:
                    self._active_cycled[-1] = True
            else:
                if self._active_deps:
                    self._active_deps[-1].add(name)
                if name.startswith("--cmux-"):
                    inner = [self.resolve(value, seen | {name}) for value in self.defs[name]]
                    values = [r.ms for r in inner if r.ms is not None]
                    return Resolved(True, max(values) if values else None, name)
                results = [self.resolve(value, seen | {name}) for value in self.defs[name]]
                # A 0 definition is an off switch (motion off, no entrance), not a duration of its own.
                results = [r for r in results if r.tokened or (r.ms is not None and r.ms >= 1)]
                if results:
                    tokened = all(r.tokened for r in results)
                    values = [r.ms for r in results if r.ms is not None]
                    return Resolved(tokened, max(values) if values else None, next((r.token for r in results if r.token), None))
        if fallback:
            inner = self.resolve(fallback, seen)
            return Resolved(inner.tokened, inner.ms, inner.token, inner.raw_literal)
        return Resolved(False, None)

    def resolve_calc(self, token: str, seen: frozenset) -> Resolved:
        body = token[5:-1]
        parts = _CALC_PARTS_RE.findall(body)
        tokened, raw_literal, values, ops = True, False, [], []
        for part in parts:
            if part in "*/+-" and len(part) == 1:
                ops.append(part)
                continue
            if part.startswith("var("):
                r = self.resolve(part, seen)
                tokened &= r.tokened
                values.append(r.ms)
                continue
            lit = literal_ms(part)
            if lit is not None:
                tokened, raw_literal = False, True
                values.append(lit)
            else:
                values.append(float(part))
        ms = values[0] if values else None
        for op, value in zip(ops, values[1:]):
            if ms is None or value is None:
                ms = None
                break
            ms = ms * value if op == "*" else ms / value if op == "/" else ms + value if op == "+" else ms - value
        # A token multiplied or offset off the scale is no longer the token.
        if tokened and ms is not None and round(ms) not in self.scale["on_scale"]:
            tokened = False
        token = next((self.resolve(p, seen).token for p in parts if p.startswith("var(")), None)
        return Resolved(tokened, ms, token, raw_literal)


DECLARATION_CSS = re.compile(
    r"(?<![\w-])(?:-webkit-)?(transition|transition-duration|animation|animation-duration|--[\w-]+)\s*:\s*([^;{}]*)")
DECLARATION_SCRIPT = re.compile(
    r"(?<![\w-])[\"']?(?:-webkit-)?(transition|transition-duration|animation|animation-duration|transitionDuration|"
    r"animationDuration|WebkitTransition|--[\w-]+)[\"']?"
    # `transition: ...` in a style object or CSS string, `el.style.transition = "..."`,
    # `style.setProperty("transition", "...")`.
    r"(?:\s*:|\s*=(?![=>])|\s*,)\s*([^;{}\n]*)")
TAILWIND = re.compile(r"(?<![\w-])duration-(\d+|\[[^\]\s]+\]|\([^)\s]+\))(?![\w-])")
SCRIPT_CONST = re.compile(r"\b(?:const|let|var)\s+([A-Z][A-Z0-9_]*_MS)\s*(?::\s*\w+\s*)?=\s*([^;\n]+)")
# test/motion-scale.ts MOTION_CONST: a constant named for a motion's length (a *_SETTLE_MS is a timer, not one).
MOTION_CONST = re.compile(r"(?:^|_)(?:FADE|FOLD|SHIFT|GLIDE|SLIDE|SWIPE|MOTION|ANIM|ANIMATION|TRANSITION)(?:_[A-Z]+)*_MS$")
# A hover-intent ramp or wait: the pointer's stay drives it, so it is not a state change (desktop.css
# --cmux-hover-reveal-in).
INTENT_NAME = re.compile(r"hover-reveal|dwell|intent", re.I)
CAMEL = {"transitionDuration": "transition-duration", "animationDuration": "animation-duration",
         "WebkitTransition": "transition"}


def _line_index(text: str):
    starts = [0]
    for m in re.finditer("\n", text):
        starts.append(m.end())
    import bisect
    return lambda offset: bisect.bisect_right(starts, offset)


_AS_CONST_RE = re.compile(r"\s+as\s+const\b|\s+satisfies\s+\w+")
_NUM_LIT_RE = re.compile(r"\d[\d_]*(?:\.\d+)?")
_TERNARY_RE = re.compile(r"[^?]+\?\s*([^:]+):\s*(.+)")
_IDENT_FULL_RE = re.compile(r"[A-Za-z_]\w*")
_WS_RE = re.compile(r"\s+")
_ALL_SCRIPT_CONST_RE = re.compile(r"\b(?:const|let|var)\s+([A-Za-z_]\w*)\s*(?::\s*\w+\s*)?=\s*([^;\n]+)")
_ANIMATE_CALL_RE = re.compile(r"\.animate\??\.?\(")
_DUR_PROP_RE = re.compile(r"\bduration\s*:\s*([^,}\n]+)")
_POS_DUR_RE = re.compile(r",\s*(\d[\d_]*)\s*$")
_ITER_INF_RE = re.compile(r"iterations\s*:\s*Infinity")
_DECL_SCRIPT_NEEDLES = ("transition", "animation", "Transition", "--")
_DECL_CSS_NEEDLES = ("transition", "animation", "--")


def script_number(expr: str, consts: dict[str, str], depth: int = 0) -> tuple[bool, list[float]]:
    """(tokened, literal values) of a script expression: a number, a same-file constant, a MOTION_* read."""
    expr = expr.strip().rstrip(",")
    if "as" in expr or "satisfies" in expr:
        expr = _AS_CONST_RE.sub("", expr)
    if TOKEN_EXPR.search(expr):
        return True, []
    if _NUM_LIT_RE.fullmatch(expr):
        return False, [float(expr.replace("_", ""))]
    ternary = _TERNARY_RE.fullmatch(expr)
    if ternary and depth < 4:
        a = script_number(ternary.group(1), consts, depth + 1)
        b = script_number(ternary.group(2), consts, depth + 1)
        return a[0] and b[0] if (a[1] or b[1]) else a[0] or b[0], a[1] + b[1]
    if _IDENT_FULL_RE.fullmatch(expr) and expr in consts and depth < 4:
        return script_number(consts[expr], consts, depth + 1)
    return False, []


def scan_web_file(surface: str, rel: str, text: str, defs: WebDefs, out: list[Site],
                  pre_body: str | None = None) -> None:
    script = rel.endswith((".ts", ".tsx"))
    body = pre_body if pre_body is not None else blank_comments(text, script)
    has_decl = (
        "transition" in body
        or "animation" in body
        or (script and "Transition" in body)
        or ("--" in body and _CSS_VAR_HINT.search(body) is not None)
    )
    has_tw = "duration-" in body
    has_ms = script and "_MS" in body
    has_anim = script and ".animate" in body
    if not (has_decl or has_tw or has_ms or has_anim):
        return
    if script and "${" in body:
        body = substitute_js(body)
    line_of = None
    lines: list[str] | None = None
    token_file = rel.startswith(WEB_MOTION_TOKEN_FILES)

    def get_line(offset: int) -> int:
        nonlocal line_of
        if line_of is None:
            line_of = _line_index(body)
        return line_of(offset)

    def allowed(line: int) -> bool:
        nonlocal lines
        if lines is None:
            lines = text.split("\n")
        here = lines[line - 1] if 0 < line <= len(lines) else ""
        above = lines[line - 2] if line > 1 else ""
        return bool(ALLOW.search(here) or (ALLOW.search(above) and above.strip().startswith(("/*", "//", "*"))))

    def add(line: int, snippet: str, res: Resolved, loop: bool, kind: str = "site") -> None:
        snippet = _WS_RE.sub(" ", snippet.strip())[:160]
        loop = loop or bool(res.token and INTENT_NAME.search(res.token)) or bool(INTENT_NAME.search(snippet))
        out.append(Site(surface, rel, line, snippet, res.tokened, res.ms, loop, allowed(line), res.token, kind,
                        res.raw_literal))

    pattern = DECLARATION_SCRIPT if script else DECLARATION_CSS
    for m in (pattern.finditer(body) if has_decl else ()):
        value = m.group(2).strip()
        if script and value[:1] in "\"'`" and value.endswith(")"):
            value = value[:-1].strip()  # setProperty("transition", "opacity 120ms")
        prop, value = m.group(1), value.strip().strip("\"'`").strip()
        prop = CAMEL.get(prop, prop)
        line = get_line(m.start())
        if prop.startswith("--"):
            if not value or WAIT_NAME.search(prop):
                continue
            first = next((t for t in split_top(split_top(value, ",")[0], " ") if is_time_token(t)), None)
            if first is None:
                continue
            res = defs.resolve(first)
            if res.ms is not None and res.ms < 1:
                continue
            loop = bool(LOOP_NAME.search(prop)) or (res.ms is not None and res.ms >= LOOP_MIN_MS and not res.tokened)
            if token_file and rel.endswith(".css"):
                res = Resolved(True, res.ms, prop, res.raw_literal)
            add(line, f"{prop}: {value}", res, loop and (res.ms is None or res.ms >= LOOP_MIN_MS), "def")
            continue
        if value in ("none", "", "unset", "initial", "inherit"):
            continue
        items = split_top(value, ",")
        for item in items:
            tokens = split_top(item, " ")
            if prop.endswith("-duration"):
                duration = item if is_time_token(item) else None
            else:
                duration = next((t for t in tokens if is_time_token(t)), None)
            if duration is None:
                continue
            res = defs.resolve(duration)
            if res.ms is not None and res.ms < 1:
                continue
            loop = "infinite" in tokens or prop == "animation-duration" and (res.ms or 0) >= LOOP_MIN_MS
            if not loop and m.group(1).startswith("animation") and res.token and LOOP_NAME.search(res.token):
                loop = True
            add(line, f"{prop}: {item}", res, loop)
    if has_tw:
        for m in TAILWIND.finditer(body):
            raw = m.group(1)
            token = raw[1:-1] if raw.startswith("[") else f"var({raw[1:-1]})" if raw.startswith("(") else f"{raw}ms"
            res = defs.resolve(token)
            if res.ms is not None and res.ms < 1:
                continue
            add(get_line(m.start()), m.group(0), res, False)
    if not (has_ms or has_anim):
        return
    consts = {m.group(1): m.group(2) for m in SCRIPT_CONST.finditer(body)} if has_ms else {}
    for m in _ALL_SCRIPT_CONST_RE.finditer(body):
        consts.setdefault(m.group(1), m.group(2))
    if has_ms:
        for m in SCRIPT_CONST.finditer(body):
            name = m.group(1)
            if not MOTION_CONST.search(name) or WAIT_NAME.search(name):
                continue
            tokened, values = script_number(m.group(2), consts)
            if not tokened and not values:
                continue
            ms = max(values) if values else None
            if ms is not None and ms < 1:
                continue
            add(get_line(m.start()), m.group(0), Resolved(tokened or token_file, ms, name if tokened else None, bool(values)),
                False, "def")
    if has_anim:
        for m in _ANIMATE_CALL_RE.finditer(body):
            window = body[m.end():m.end() + 900]
            depth, end = 1, len(window)
            for i, ch in enumerate(window):
                if ch in "([{":
                    depth += 1
                elif ch in ")]}":
                    depth -= 1
                    if depth == 0:
                        end = i
                        break
            call = window[:end]
            dur = _DUR_PROP_RE.search(call)
            if dur is None:
                positional = _POS_DUR_RE.search(call)
                if not positional:
                    continue
                expr = positional.group(1)
            else:
                expr = dur.group(1)
            tokened, values = script_number(expr, consts)
            ms = max(values) if values else None
            if ms is not None and ms < 1:
                continue
            loop = bool(_ITER_INF_RE.search(call))
            add(get_line(m.start()), "animate(" + call.replace("\n", " ")[:120], Resolved(tokened, ms, None, bool(values)), loop)


def web_files(root: Path, trees: tuple[str, ...]) -> list[str]:
    files: list[str] = []
    root_str = str(root).rstrip(os.sep)
    prefix_len = len(root_str) + 1
    skip_dirs = WEB_SKIP_DIRS
    keep_roots = WEB_KEEP_ROOTS
    for tree in trees:
        base = os.path.join(root_str, tree)
        if not os.path.isdir(base):
            continue
        is_first_party = tree == "first-party-apps"
        stack = [base]
        while stack:
            directory = stack.pop()
            rel_dir = directory[prefix_len:].replace(os.sep, "/")
            skip_files = (
                is_first_party
                and "/web-src" not in rel_dir + "/"
                and rel_dir.count("/") >= 1
                and "web-src" not in rel_dir.split("/")
            )
            try:
                with os.scandir(directory) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            is_dir = entry.is_dir(follow_symlinks=True)
                        except OSError:
                            continue
                        if is_dir:
                            if not entry.is_symlink():
                                if name not in skip_dirs or f"{rel_dir}/{name}" in keep_roots:
                                    stack.append(entry.path)
                            continue
                        if skip_files:
                            continue
                        if name.endswith(WEB_SUFFIXES) and not WEB_SKIP_FILE.search(name):
                            files.append(f"{rel_dir}/{name}")
            except OSError:
                continue
    return sorted(files)


_WEB_VAR_DEF = re.compile(r"(?<![\w-])(--[\w-]+)\s*:\s*([^;{}\n]*)")
_WEB_SCRIPT_ANY_B = (b"transition", b"animation", b"Transition", b"duration-", b"_MS", b".animate")
_WEB_CSS_ANY_B = (b"transition", b"animation", b"duration-")
def _has_web_script_needle_b(raw: bytes) -> bool:
    return (
        b"transition" in raw
        or b"animation" in raw
        or b"Transition" in raw
        or b"duration-" in raw
        or b"_MS" in raw
        or b".animate" in raw
    )


def _has_web_css_needle_b(raw: bytes) -> bool:
    return b"transition" in raw or b"animation" in raw or b"duration-" in raw

_FORK_MIN_ITEMS = 128


def _can_use_fork_pool(n_items: int) -> bool:
    return (
        n_items >= _FORK_MIN_ITEMS
        and min(os.cpu_count() or 1, 8) >= 2
        and threading.active_count() == 1
        and hasattr(os, "fork")
        and getattr(sys.modules.get(__name__), "_mi_web_phase1_chunk", None) is _mi_web_phase1_chunk
    )


def open_pool():
    """Open a bounded fork worker pool for sharing across inventory() and raw_colours(), or None if unavailable."""
    workers = min(os.cpu_count() or 1, 8)
    if (
        workers < 2
        or threading.active_count() != 1
        or not hasattr(os, "fork")
        or getattr(sys.modules.get(__name__), "_mi_web_phase1_chunk", None) is not _mi_web_phase1_chunk
    ):
        return None
    try:
        return multiprocessing.get_context("fork").Pool(processes=workers)
    except (OSError, ValueError):
        return None


def _chunked(items: list, workers: int) -> list[list]:
    size = max(32, (len(items) + workers * 4 - 1) // (workers * 4))
    return [items[i : i + size] for i in range(0, len(items), size)]


def _read_bytes_cached(root_str: str, rel: str, raw_cache: dict[str, bytes] | None) -> bytes | None:
    if raw_cache is not None:
        cached = raw_cache.get(rel)
        if cached is not None:
            return cached
    try:
        with open(os.path.join(root_str, rel), "rb") as handle:
            raw = handle.read()
    except OSError:
        return None
    if raw_cache is not None:
        raw_cache[rel] = raw
    return raw


def _web_phase1_one(
    surface: str, rel: str, raw: bytes
) -> tuple[str, str, str, str, list[tuple[str, str]]] | None:
    script = rel.endswith((".ts", ".tsx"))
    has_non_var = _has_web_script_needle_b(raw) if script else _has_web_css_needle_b(raw)
    if b"--" in raw:
        if script:
            has_var = _SCRIPT_VAR_DECL_HINT_B.search(raw) is not None or (
                b"/*" in raw and _CSS_VAR_HINT_B.search(raw) is not None
            )
        else:
            has_var = b":" in raw and (
                _CSS_VAR_DECL_HINT_B.search(raw) is not None
                or (b"/*" in raw and _CSS_VAR_HINT_B.search(raw) is not None)
            )
    else:
        has_var = False
    if not has_non_var and not has_var:
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    body = blank_comments(text, script)
    var_defs: list[tuple[str, str]] = []
    if has_var and "--" in body:
        for m in _WEB_VAR_DEF.finditer(body):
            var_defs.append((m.group(1), m.group(2).strip().strip("\"'`")))
    return (rel, surface, text, body, var_defs)


def _mi_web_phase1_chunk(
    args: tuple[str, list[tuple[str, str]]]
) -> list[tuple[str, str, str, str, list[tuple[str, str]]]]:
    root_str, items = args
    out = []
    for surface, rel in items:
        try:
            with open(os.path.join(root_str, rel), "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        res = _web_phase1_one(surface, rel, raw)
        if res is not None:
            out.append(res)
    return out


def _mi_web_phase2_chunk(args: tuple[WebDefs, list[tuple[str, str, str, str]]]) -> list[Site]:
    defs, items = args
    sites: list[Site] = []
    for rel, surface, text, body in items:
        scan_web_file(surface, rel, text, defs, sites, pre_body=body)
    return sites


def scan_web(
    root: Path,
    scale: dict,
    *,
    _raw_cache: dict[str, bytes] | None = None,
    _body_cache: dict[str, str] | None = None,
    _pool=None,
) -> list[Site]:
    defs = WebDefs(scale)
    texts: dict[str, tuple[str, str, str]] = {}
    root_str = str(root)
    work: list[tuple[str, str]] = []
    for surface, trees in WEB_TREES.items():
        for rel in web_files(root, trees):
            work.append((surface, rel))

    own_pool = None
    pool = _pool
    use_pool = _raw_cache is None and (pool is not None or _can_use_fork_pool(len(work)))
    if use_pool and pool is None:
        own_pool = open_pool()
        pool = own_pool
    try:
        if pool is not None and len(work) >= _FORK_MIN_ITEMS and _raw_cache is None:
            workers = min(os.cpu_count() or 1, 8)
            chunks = [(root_str, c) for c in _chunked(work, workers)]
            for part in pool.map(_mi_web_phase1_chunk, chunks):
                for rel, surface, text, body, var_defs in part:
                    if _body_cache is not None:
                        _body_cache[rel] = body
                    texts[rel] = (surface, text, body)
                    for k, v in var_defs:
                        defs.add(k, v)
            phase2_items = [(rel, surface, text, body) for rel, (surface, text, body) in texts.items()]
            if len(phase2_items) >= _FORK_MIN_ITEMS:
                p2_chunks = [(defs, c) for c in _chunked(phase2_items, workers)]
                sites: list[Site] = []
                for part in pool.map(_mi_web_phase2_chunk, p2_chunks):
                    sites.extend(part)
                return sites
        else:
            for surface, rel in work:
                raw = _read_bytes_cached(root_str, rel, _raw_cache)
                if raw is None:
                    continue
                res = _web_phase1_one(surface, rel, raw)
                if res is None:
                    continue
                _, _, text, body, var_defs = res
                if _body_cache is not None:
                    _body_cache[rel] = body
                texts[rel] = (surface, text, body)
                for k, v in var_defs:
                    defs.add(k, v)
        sites = []
        for rel, (surface, text, body) in texts.items():
            scan_web_file(surface, rel, text, defs, sites, pre_body=body)
        return sites
    finally:
        if own_pool is not None:
            own_pool.close()
            own_pool.join()


# --- Native ------------------------------------------------------------------------------------------------------

GATE_CALL = re.compile(
    r"(?:\bMotion\.[a-z]\w*|\b[a-z]\w*(?:Gate|gate|Motion|motion))\.(animate|animateTimed|animateExit|set|springAnimation|"
    r"scheduledFade|spinAnimation|stepAnimation|framesAnimation|pulseAnimation|flashAnimation|passOverAnimation|"
    r"crossfadeInPlace|animation|attentionAnimation|attentionGlowHold|revealLaunchMark|concealLaunchMark|"
    r"marqueeAnimation|sweepAnimation|wiggleAnimation|nudgeAnimation|transaction|sampledKeyframes|moveAnimation)\(")
LOOP_CALL = re.compile(r"spinAnimation|pulseAnimation|flashAnimation|marqueeAnimation|sweepAnimation|wiggleAnimation|"
                       r"nudgeAnimation|passOverAnimation|stepAnimation|framesAnimation")
RAW_NATIVE = re.compile(
    r"\b(CABasicAnimation|CASpringAnimation|CAKeyframeAnimation|CATransition|CAAnimationGroup)\(|"
    r"\bNSAnimationContext\.(runAnimationGroup|animate)\b|\bwithAnimation\s*[({]|"
    r"(?<![A-Za-z0-9_\)])\.animation\((?!forKey:)(?![^\n]*\bMotion\.[a-z][A-Za-z]*\.animation\()|"
    r"\.(transition|contentTransition|symbolEffect|matchedGeometryEffect)\(|\b(phaseAnimator|keyframeAnimator)\b|"
    r"\.animator\(\)")
NATIVE_PREFILTER = re.compile(r"nimat|[Mm]otion|[Gg]ate\.|ransition|Effect|CA[A-Z]")
NATIVE_PREFILTER_B = re.compile(rb"nimat|[Mm]otion|[Gg]ate\.|ransition|Effect|CA[A-Z]")
NATIVE_ALLOW = re.compile(r"//\s*motion(:\s*allow|-allow:)\s*\S")
NATIVE_LITERAL = re.compile(r"(?<![\w.])(\d*\.\d+|\d+)\b")


def swift_code(line: str) -> str:
    if "//" not in line:
        return line
    in_string = False
    for i, ch in enumerate(line):
        if ch == '"':
            in_string = not in_string
        elif not in_string and line.startswith("//", i):
            return line[:i]
    return line


_ANIMATOR_GATE_RE = re.compile(r"\bMotion\.|\bgate\.")


def _scan_native_bytes(rel: str, raw: bytes) -> list[Site]:
    if NATIVE_PREFILTER_B.search(raw) is None:
        return []
    text = raw.decode("utf-8")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = text.splitlines()
    use_finditer = len(lines) == (text.count("\n") + (0 if text.endswith("\n") else 1)) if text else True
    sites: list[Site] = []
    if use_finditer:
        line_of = None
        last_index = -1
        for m in NATIVE_PREFILTER.finditer(text):
            if line_of is None:
                line_of = _line_index(text)
            index = line_of(m.start()) - 1
            if index == last_index:
                continue
            last_index = index
            line = lines[index]
            stripped = line.strip()
            if stripped.startswith(("//", "*", "///")):
                continue
            code = swift_code(line)
            allowed = bool(NATIVE_ALLOW.search(line) or (index and NATIVE_ALLOW.search(lines[index - 1])))
            gate = GATE_CALL.findall(code)
            for member in gate:
                sites.append(Site("native", rel, index + 1, stripped[:160], True, None,
                                  bool(LOOP_CALL.search(member)), allowed, member))
            if not gate and RAW_NATIVE.search(code):
                window = "\n".join(swift_code(l) for l in lines[max(0, index - 40):index + 41])
                if ".animator()" in code and _ANIMATOR_GATE_RE.search(window) and not allowed:
                    continue
                if not allowed:
                    continue
                sites.append(Site("native", rel, index + 1, stripped[:160], False, None, False, True))
        return sites
    for index, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith(("//", "*", "///")):
            continue
        if not NATIVE_PREFILTER.search(line):
            continue
        code = swift_code(line)
        allowed = bool(NATIVE_ALLOW.search(line) or (index and NATIVE_ALLOW.search(lines[index - 1])))
        gate = GATE_CALL.findall(code)
        for member in gate:
            sites.append(Site("native", rel, index + 1, stripped[:160], True, None,
                              bool(LOOP_CALL.search(member)), allowed, member))
        if not gate and RAW_NATIVE.search(code):
            window = "\n".join(swift_code(l) for l in lines[max(0, index - 40):index + 41])
            if ".animator()" in code and _ANIMATOR_GATE_RE.search(window) and not allowed:
                continue
            if not allowed:
                continue
            sites.append(Site("native", rel, index + 1, stripped[:160], False, None, False, True))
    return sites


def _mi_native_chunk(args: tuple[str, list[str]]) -> list[Site]:
    root_str, rels = args
    sites: list[Site] = []
    for rel in rels:
        try:
            with open(os.path.join(root_str, rel), "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        sites.extend(_scan_native_bytes(rel, raw))
    return sites


def _native_files(root: Path) -> list[str]:
    base = root / NATIVE_SOURCES
    if not base.is_dir():
        return []
    root_str = str(root).rstrip(os.sep)
    prefix_len = len(root_str) + 1
    files: list[str] = []
    stack = [str(base)]
    while stack:
        directory = stack.pop()
        try:
            with os.scandir(directory) as it:
                for entry in it:
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        if not entry.is_symlink():
                            stack.append(entry.path)
                        continue
                    name = entry.name
                    if not name.endswith(".swift"):
                        continue
                    rel = entry.path[prefix_len:].replace(os.sep, "/")
                    if rel.startswith(NATIVE_TOKEN_DIRS):
                        continue
                    files.append(rel)
        except OSError:
            continue
    return sorted(files)


def scan_native(root: Path, *, _raw_cache: dict[str, bytes] | None = None, _pool=None) -> list[Site]:
    rels = _native_files(root)
    if not rels:
        return []
    root_str = str(root)
    own_pool = None
    pool = _pool
    use_pool = _raw_cache is None and (pool is not None or _can_use_fork_pool(len(rels)))
    if use_pool and pool is None:
        own_pool = open_pool()
        pool = own_pool
    try:
        if pool is not None and len(rels) >= _FORK_MIN_ITEMS and _raw_cache is None:
            workers = min(os.cpu_count() or 1, 8)
            chunks = [(root_str, c) for c in _chunked(rels, workers)]
            sites: list[Site] = []
            for part in pool.map(_mi_native_chunk, chunks):
                sites.extend(part)
            return sites
        sites = []
        for rel in rels:
            raw = _read_bytes_cached(root_str, rel, _raw_cache)
            if raw is None:
                continue
            sites.extend(_scan_native_bytes(rel, raw))
        return sites
    finally:
        if own_pool is not None:
            own_pool.close()
            own_pool.join()


def spring_visible_end(response: float, damping: float) -> float:
    """Seconds until a unit step stays within 0.5% of its target (SpringParameters.perceivedDuration)."""
    omega = 2 * math.pi / max(response, 0.001)
    zeta = damping
    dt, t, last = 1 / 480, 0.0, 0.0
    while t < 3:
        t += dt
        if zeta < 1:
            wd = omega * math.sqrt(1 - zeta * zeta)
            x = 1 - math.exp(-zeta * omega * t) * (math.cos(wd * t) + zeta * omega / wd * math.sin(wd * t))
        elif zeta == 1:
            x = 1 - math.exp(-omega * t) * (1 + omega * t)
        else:
            r1 = -omega * (zeta - math.sqrt(zeta * zeta - 1))
            r2 = -omega * (zeta + math.sqrt(zeta * zeta - 1))
            x = 1 - (r2 * math.exp(r1 * t) - r1 * math.exp(r2 * t)) / (r2 - r1)
        if abs(1 - x) > 0.005:
            last = t
        if t > last + 0.25:
            break
    return last


AMBIENT_NATIVE = {"highlight", "hibernateRing", "focusFlash", "wallpaper"}  # MotionScaleTests.ambientFades


def native_tokens(root: Path, scale: dict) -> list[Site]:
    """MotionTunables' fades, springs and loops, with their lengths."""
    path = root / NATIVE_SOURCES / "CmuxNextDesignTokens/Motion/MotionTunables.swift"
    out: list[Site] = []
    if not path.exists():
        return out
    rel = path.relative_to(root).as_posix()
    steps = {f"MotionScale.{k}": v for k, v in scale["steps"].items()}
    steps["MotionScale.spinnerPeriod"] = scale["spinner"]
    section = None
    for index, line in enumerate(path.read_text().splitlines()):
        if "springDefaults:" in line:
            section = "spring"
        elif "fadeDefaults:" in line:
            section = "fade"
        elif "loopDefaults:" in line:
            section = "loop"
        elif line.strip() == "]":
            section = None
        if section == "spring":
            m = re.search(r"\.(\w+):\s*\(SpringParameters\(response:\s*([\d.]+),\s*dampingFraction:\s*([\d.]+)\)", line)
            if m:
                end = spring_visible_end(float(m.group(2)), float(m.group(3))) * 1000
                out.append(Site("native", rel, index + 1, f"spring .{m.group(1)} response {m.group(2)} "
                                f"(ends visibly at {end:.0f} ms)", True, round(end), False, False, f"spring.{m.group(1)}", "def"))
        elif section in ("fade", "loop"):
            m = re.search(r"\.(\w+):\s*\(([\w.]+),", line)
            if m:
                value = m.group(2)
                ms = steps.get(value)
                tokened = ms is not None
                if ms is None:
                    try:
                        ms = float(value) * 1000
                    except ValueError:
                        continue
                loop = section == "loop" or m.group(1) in AMBIENT_NATIVE
                out.append(Site("native", rel, index + 1, f"{section} .{m.group(1)} = {value}", tokened, ms, loop,
                                False, f"{section}.{m.group(1)}", "def"))
    return out


def rust_tokens(root: Path, scale: dict) -> list[Site]:
    path = root / DESIGN_TOKENS
    out: list[Site] = []
    if not path.exists():
        return out
    motion = json.loads(path.read_text()).get("motion", {})
    on_scale = scale["on_scale"]
    for name, entry in motion.get("springs", {}).items():
        value = entry["value"]
        end = round(spring_visible_end(value["response"], value["dampingFraction"]) * 1000)
        out.append(Site("rust", DESIGN_TOKENS, 0, f"motion.springs.{name} response {value['response']} "
                        f"(ends visibly at {end} ms)", True, end, False, False, f"springs.{name}", "def"))
    for name, entry in motion.get("tweens", {}).items():
        if not isinstance(entry, dict) or not isinstance(entry.get("value"), dict):
            continue
        ms = entry["value"]["duration"] * 1000
        out.append(Site("rust", DESIGN_TOKENS, 0, f"motion.tweens.{name} = {ms:g} ms {entry['value'].get('curve')}",
                        round(ms) in on_scale, ms, False, False, f"tweens.{name}", "def"))
    for name, value in motion.get("fades", {}).items():
        value = value.get("value") if isinstance(value, dict) else value
        if not isinstance(value, (int, float)):
            continue
        ms = value * 1000
        out.append(Site("rust", DESIGN_TOKENS, 0, f"motion.fades.{name} = {ms:g} ms", round(ms) in on_scale, ms,
                        name in AMBIENT_NATIVE, False, f"fades.{name}", "def"))
    for name, value in motion.get("loops", {}).items():
        value = value.get("value") if isinstance(value, dict) else value
        if not isinstance(value, (int, float)):
            continue
        out.append(Site("rust", DESIGN_TOKENS, 0, f"motion.loops.{name} = {value * 1000:g} ms", True, value * 1000,
                        True, False, f"loops.{name}", "def"))
    return out


# --- The inventory -----------------------------------------------------------------------------------------------


@dataclass
class Inventory:
    sites: list[Site] = field(default_factory=list)

    def by_surface(self) -> dict[str, list[Site]]:
        out: dict[str, list[Site]] = {}
        for site in self.sites:
            out.setdefault(site.surface, []).append(site)
        return out


def inventory(
    root: Path = REPO,
    *,
    _raw_cache: dict[str, bytes] | None = None,
    _body_cache: dict[str, str] | None = None,
    _pool=None,
) -> Inventory:
    scale = load_scale(root)
    own_pool = None
    pool = _pool
    if pool is None and _raw_cache is None:
        own_pool = open_pool()
        pool = own_pool
    try:
        sites = (
            scan_native(root, _raw_cache=_raw_cache, _pool=pool)
            + native_tokens(root, scale)
            + scan_web(root, scale, _raw_cache=_raw_cache, _body_cache=_body_cache, _pool=pool)
            + rust_tokens(root, scale)
        )
        return Inventory(sites)
    finally:
        if own_pool is not None:
            own_pool.close()
            own_pool.join()


def coverage(inv: Inventory, scale_on: set | None = None) -> dict:
    surfaces = {}
    total_sites = total_tokened = 0
    for surface, sites in sorted(inv.by_surface().items()):
        anims = [s for s in sites if s.kind == "site"]
        defs = [s for s in sites if s.kind == "def"]
        tokened = sum(1 for s in anims if s.tokened)
        total_sites += len(anims)
        total_tokened += tokened
        surfaces[surface] = {
            "animations": len(anims),
            "tokened": tokened,
            "coverage": round(tokened / len(anims), 4) if anims else None,
            "loops": sum(1 for s in anims if s.loop),
            "allowed": sum(1 for s in anims if s.allowed),
            "slow": sum(1 for s in anims if s.slow),
            "token_defs": len(defs),
            "token_defs_slow": sum(1 for s in defs if s.slow),
        }
    slow = [
        {"surface": s.surface, "file": s.file, "line": s.line, "ms": s.ms, "kind": s.kind, "tokened": s.tokened,
         "allowed": s.allowed, "text": s.text}
        for s in sorted(inv.sites, key=lambda s: (-(s.ms or 0), s.file, s.line)) if s.slow
    ]
    return {
        "schema": "cmux-next.motion-coverage/1",
        "slow_ms": SLOW_MS,
        "coverage": round(total_tokened / total_sites, 4) if total_sites else None,
        "animations": total_sites,
        "tokened": total_tokened,
        "surfaces": surfaces,
        "slow": slow,
    }


# --- Raw colours -------------------------------------------------------------------------------------------------

COLOUR_TREES = ("webviews/src", NATIVE_SOURCES)
# Theme data and the colour token definitions: a literal colour there is the token itself (check-system-blue.py SKIP,
# plus the files that define the page and native tokens).
COLOUR_TOKEN_PATHS = (
    "webviews/src/theme/", "webviews/src/syntax-colors.ts", "webviews/src/appearance.ts", "webviews/src/pierre-options.ts",
    "webviews/src/find/", "webviews/src/gallery/", "webviews/src/pages/shared/desktop.css", "webviews/src/styles.css",
    "webviews/src/agent-session/shared/styles.css", "webviews/src/agent-session/shared/agentBrands.generated.ts",
    "webviews/src/agent-session/acpmux/diffTheme.ts", "webviews/src/agent-session/acpmux/projectGlyphs.tsx",
    "webviews/src/agent-session/acpmux-preview/",
    "webviews/src/pages/settings/mockThemes.ts", "webviews/src/prototypes/",
    f"{NATIVE_SOURCES}/CmuxNextDesignTokens/", f"{NATIVE_SOURCES}/CmuxNextDesign/GroupColor",
    f"{NATIVE_SOURCES}/CmuxNextDesign/ThemeRGB", f"{NATIVE_SOURCES}/CmuxNextSettings/Schema/SettingsSchema+Samples.generated.swift",
)
COLOUR_TOKEN_NAME = re.compile(r"(?:Palette|Theme|Colors?|Tokens?)(?:\+\w+)?\.swift$|[Mm]ock|Fixture|Demo|Playground")
# A reviewed exception: `colour-allow: <reason>` (or `color-allow:`) on the line, or in a comment on the line
# above it (as a `motion-allow:` duration's mark may be).
COLOUR_ALLOW = re.compile(r"colou?r-allow:\s*\S")
COMMENT_LINE = re.compile(r"^\s*(?://|/\*|\*|\{/\*)")


def colour_allowed(lines: list[str], index: int) -> bool:
    here = lines[index] if index < len(lines) else ""
    above = lines[index - 1] if 0 < index <= len(lines) else ""
    return bool(COLOUR_ALLOW.search(here) or (COLOUR_ALLOW.search(above) and COMMENT_LINE.match(above)))


HEX = re.compile(r"(?<![\w&#-])#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})(?![\w-])")
FUNC_COLOUR = re.compile(r"(?<![\w-])(?:rgba?|hsla?|hwb|oklch|oklab|lab|lch)\(\s*(?!var\(|from\b)[\d.+-]")
SWIFT_COLOUR = re.compile(
    r"\b(?:NSColor|UIColor|Color|CGColor|SwiftUI\.Color)\s*\(\s*(?:calibrated|srgb|device|displayP3)?"
    r"(?:[Rr]ed|[Ww]hite|[Hh]ue|[Gg]ray|hex|genericGamma22White)\s*:"
    r"|\bCGColor\(\s*(?:srgbRed|gray|red|genericGrayGamma2_2Gray)\s*:|\b(?:NSColor|Color)\(\s*hex\b"
    r"|(?<![\w.])\.init\(\s*(?:srgb|calibrated|device)?[Rr]ed:\s*[\d.]")


_CSS_VAR_DECL_RE = re.compile(r"(?<![\w-])--[\w-]+\s*:\s*([^;{}]*)")
_VAR_CALL_RE = re.compile(r"var\([^()]*(?:\([^()]*\)[^()]*)*\)")
_WEB_COLOUR_NEEDLES_B = (b"#", b"rgb(", b"rgba(", b"hsl(", b"hsla(", b"hwb(", b"oklch(", b"oklab(", b"lab(", b"lch(")
_WEB_COLOUR_NEEDLES = ("#", "rgb(", "rgba(", "hsl(", "hsla(", "hwb(", "oklch(", "oklab(", "lab(", "lch(")


def colour_files(root: Path) -> list[str]:
    files: list[str] = []
    root_str = str(root).rstrip(os.sep)
    prefix_len = len(root_str) + 1
    skip_dirs = WEB_SKIP_DIRS
    for tree in COLOUR_TREES:
        base = os.path.join(root_str, tree)
        if not os.path.isdir(base):
            continue
        stack = [base]
        while stack:
            directory = stack.pop()
            try:
                with os.scandir(directory) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            is_dir = entry.is_dir(follow_symlinks=True)
                        except OSError:
                            continue
                        if is_dir:
                            if not entry.is_symlink() and name not in skip_dirs:
                                stack.append(entry.path)
                            continue
                        if not name.endswith((".swift", ".css", ".ts", ".tsx")) or WEB_SKIP_FILE.search(name):
                            continue
                        if COLOUR_TOKEN_NAME.search(name):
                            continue
                        rel = entry.path[prefix_len:].replace(os.sep, "/")
                        if rel.startswith(COLOUR_TOKEN_PATHS):
                            continue
                        files.append(rel)
            except OSError:
                continue
    return sorted(files)


_WEB_COLOUR_NEEDLES_RE = re.compile("|".join(re.escape(t) for t in _WEB_COLOUR_NEEDLES))


def _has_web_colour_needle_b(raw: bytes) -> bool:
    return (
        b"#" in raw
        or b"rgb(" in raw
        or b"rgba(" in raw
        or b"hsl(" in raw
        or b"hsla(" in raw
        or b"hwb(" in raw
        or b"oklch(" in raw
        or b"oklab(" in raw
        or b"lab(" in raw
        or b"lch(" in raw
    )


def _raw_colours_one(rel: str, raw: bytes, cached_body: str | None = None) -> list[tuple[int, str]]:
    swift = rel.endswith(".swift")
    is_css = not swift and rel.endswith(".css")
    if swift:
        if b"Color" not in raw and not (b".init(" in raw and (b"red:" in raw or b"Red:" in raw)):
            return []
    elif is_css:
        if b"--" not in raw or not _has_web_colour_needle_b(raw):
            return []
    else:
        if not _has_web_colour_needle_b(raw):
            return []
    text = raw.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    hits: list[tuple[int, str]] = []
    text_lines = text.splitlines()
    if swift:
        for index, raw_line in enumerate(text_lines):
            if ("Color" not in raw_line and ".init(" not in raw_line) or raw_line.lstrip().startswith(("//", "*")):
                continue
            line = swift_code(raw_line)
            if "Color" not in line and ".init(" not in line:
                continue
            found = SWIFT_COLOUR.findall(line)
            if found and not colour_allowed(text_lines, index):
                hits.append((index + 1, line.strip()[:140]))
        return hits
    body = cached_body if cached_body is not None else blank_comments(text, not is_css)
    for index, line in enumerate(body.split("\n")):
        if is_css:
            if "--" not in line or _WEB_COLOUR_NEEDLES_RE.search(line) is None:
                continue
            found = []
            for m in _CSS_VAR_DECL_RE.finditer(line):
                value = _VAR_CALL_RE.sub(" ", m.group(1))
                found += HEX.findall(value) + FUNC_COLOUR.findall(value)
        else:
            if _WEB_COLOUR_NEEDLES_RE.search(line) is None:
                continue
            found = HEX.findall(line) + FUNC_COLOUR.findall(line)
            found = [f for f in found if re.search(r"[\"'`][^\"'`]*" + re.escape(f), line)]
        if found and not colour_allowed(text_lines, index):
            hits.append((index + 1, line.strip()[:140]))
    return hits


def _mi_colours_chunk(args: tuple[str, list[str]]) -> list[tuple[str, list[tuple[int, str]]]]:
    root_str, rels = args
    out: list[tuple[str, list[tuple[int, str]]]] = []
    for rel in rels:
        try:
            with open(os.path.join(root_str, rel), "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        hits = _raw_colours_one(rel, raw)
        if hits:
            out.append((rel, hits))
    return out


def raw_colours(
    root: Path = REPO,
    *,
    _raw_cache: dict[str, bytes] | None = None,
    _body_cache: dict[str, str] | None = None,
    _pool=None,
) -> dict[str, list[tuple[int, str]]]:
    rels = colour_files(root)
    if not rels:
        return {}
    root_str = str(root)
    own_pool = None
    pool = _pool
    use_pool = _raw_cache is None and _body_cache is None and (pool is not None or _can_use_fork_pool(len(rels)))
    if use_pool and pool is None:
        own_pool = open_pool()
        pool = own_pool
    try:
        out: dict[str, list[tuple[int, str]]] = {}
        if pool is not None and len(rels) >= _FORK_MIN_ITEMS and _raw_cache is None and _body_cache is None:
            workers = min(os.cpu_count() or 1, 8)
            chunks = [(root_str, c) for c in _chunked(rels, workers)]
            for part in pool.map(_mi_colours_chunk, chunks):
                for rel, hits in part:
                    out[rel] = hits
            return out
        for rel in rels:
            raw = _read_bytes_cached(root_str, rel, _raw_cache)
            if raw is None:
                continue
            cached_body = _body_cache.get(rel) if _body_cache is not None else None
            hits = _raw_colours_one(rel, raw, cached_body=cached_body)
            if hits:
                out[rel] = hits
        return out
    finally:
        if own_pool is not None:
            own_pool.close()
            own_pool.join()


def raw_durations(inv: Inventory) -> dict[str, list[Site]]:
    """Web durations typed as literals outside the token files, and off-scale native and Rust token values."""
    out: dict[str, list[Site]] = {}
    for site in inv.sites:
        raw = False
        if site.surface in ("webviews", "apps"):
            raw = not site.tokened and not site.allowed and (site.ms is not None) and not (site.loop and site.kind == "def")
            # A literal in a webviews stylesheet declaration is webviews/scripts/check-design-tokens.ts's
            # (its own shrink-only baseline); this one takes what that ratchet cannot see: custom property
            # definitions, tokens multiplied off the scale, script strings, Web Animations and constants.
            if raw and site.surface == "webviews" and site.file.endswith(".css") and site.kind == "site" and site.literal:
                raw = False
        elif site.kind == "def" and site.surface in ("native", "rust"):
            raw = not site.tokened and not site.loop and bool(site.ms)
        # Loops (spinners, breaths, shimmers) and hover-intent ramps are not state changes: off the scale.
        raw = raw and not site.loop
        if raw:
            out.setdefault(site.file, []).append(site)
    return out


def as_json(sites: list[Site]) -> list[dict]:
    return [asdict(s) | {"slow": s.slow} for s in sites]
