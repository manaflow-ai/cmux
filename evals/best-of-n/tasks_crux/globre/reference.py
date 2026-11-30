"""Shell-style globs for cmux's file watcher: translate(pattern) -> regex source, match(pattern, path) -> bool."""
from __future__ import annotations

import re


def _class(pat: str, i: int):
    """(regex, next index) for a `[...]` class at pat[i], or None when it is not closed."""
    k = i + 1
    neg = k < len(pat) and pat[k] in "!^"
    if neg:
        k += 1
    start = k
    if k < len(pat) and pat[k] == "]":
        k += 1
    while k < len(pat) and pat[k] != "]":
        k += 2 if pat[k] == "\\" else 1
    if k >= len(pat):
        return None
    raw, body, q = pat[start:k], [], 0
    while q < len(raw):
        lit = raw[q] == "\\" and q + 1 < len(raw)
        c = raw[q + 1] if lit else raw[q]
        body.append("\\" + c if c in "\\^[]" or (lit and c == "-") else c)
        q += 2 if lit else 1
    body = "".join(body)
    rx = f"[^{body}/]" if neg else f"(?!/)[{body}]"
    return rx, k + 1


def _brace(pat: str, i: int):
    """(alternatives, next index) for a `{a,b}` group at pat[i], or None when it has no closing brace or no comma."""
    depth, k, parts, last = 0, i, [], i + 1
    while k < len(pat):
        c = pat[k]
        if c == "\\":
            k += 2
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                parts.append(pat[last:k])
                return (parts, k + 1) if len(parts) > 1 else None
        elif c == "," and depth == 1:
            parts.append(pat[last:k])
            last = k + 1
        k += 1
    return None


def _tr(pat: str, seg_start: bool) -> str:
    out, i, n = [], 0, len(pat)
    nodot = "(?!\\.)"
    while i < n:
        c = pat[i]
        if c == "*":
            j = i
            while j < n and pat[j] == "*":
                j += 1
            if j - i >= 2 and seg_start and (j == n or pat[j] == "/"):
                if j == n:
                    out.append(f"(?:{nodot}[^/]+(?:/{nodot}[^/]+)*)?")
                else:
                    out.append(f"(?:{nodot}[^/]+/)*")
                    j += 1
                i = j
                continue
            out.append((nodot if seg_start else "") + "[^/]*")
            seg_start, i = False, j
        elif c == "?":
            out.append((nodot if seg_start else "") + "[^/]")
            seg_start, i = False, i + 1
        elif c == "[" and (cls := _class(pat, i)):
            out.append((nodot if seg_start else "") + cls[0])
            seg_start, i = False, cls[1]
        elif c == "{" and (br := _brace(pat, i)):
            out.append("(?:" + "|".join(_tr(p, seg_start) for p in br[0]) + ")")
            seg_start, i = False, br[1]
        elif c == "\\" and i + 1 < n:
            out.append(re.escape(pat[i + 1]))
            seg_start, i = False, i + 2
        else:
            out.append(re.escape(c))
            seg_start, i = c == "/", i + 1
    return "".join(out)


def translate(pattern: str) -> str:
    """Regex source that matches a whole path when used with re.fullmatch."""
    dir_only = pattern.endswith("/") and len(pattern) > 1
    if pattern.startswith("/"):
        pattern = pattern[1:]
    elif "/" not in pattern:
        pattern = "**/" + pattern
    if dir_only:
        pattern = pattern[:-1]
    return _tr(pattern, True) + ("/.+" if dir_only else "")


def match(pattern: str, path: str) -> bool:
    return re.fullmatch(translate(pattern), path, re.S) is not None


def _rule(line: str):
    """(negated, regex, dir_only) for one ignore-file line, or None for a blank or comment line."""
    k = len(line)
    while k > 0 and line[k - 1] == " " and not (k >= 2 and line[k - 2] == "\\"):
        k -= 1
    line = line[:k]
    if not line or line.startswith("#"):
        return None
    neg = line.startswith("!")
    if neg:
        line = line[1:]
    elif line.startswith("\\#") or line.startswith("\\!"):
        line = line[1:]
    dir_only = line.endswith("/") and len(line) > 1
    if dir_only:
        line = line[:-1]
    if line.startswith("/"):
        line = line[1:]
    elif "/" not in line:
        line = "**/" + line
    return neg, re.compile(_tr(line, True), re.S), dir_only


def _decide(rules, path: str, is_dir: bool) -> bool:
    hit = False
    for neg, rx, dir_only in rules:
        if (is_dir or not dir_only) and rx.fullmatch(path):
            hit = not neg
    return hit


def ignored(lines: list[str], path: str, is_dir: bool = False) -> bool:
    """Whether an ignore file made of LINES ignores PATH (a file, or a directory when IS_DIR)."""
    rules = [r for r in map(_rule, lines) if r]
    parts = path.split("/")
    for n in range(1, len(parts)):
        if _decide(rules, "/".join(parts[:n]), True):
            return True
    return _decide(rules, path, is_dir)
