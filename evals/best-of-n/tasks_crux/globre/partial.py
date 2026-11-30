"""Shell-style globs for cmux's file watcher: translate(pattern) -> regex source, match(pattern, path) -> bool."""
from __future__ import annotations

import re


def _tr(pat: str) -> str:
    out, i, n = [], 0, len(pat)
    while i < n:
        c = pat[i]
        if c == "*":
            if pat.startswith("**/", i) and (i == 0 or pat[i - 1] == "/"):
                out.append("(?:[^/]+/)*")
                i += 3
                continue
            if pat.startswith("**", i):
                out.append(".*")
                i += 2
                continue
            out.append("[^/]*")
            i += 1
        elif c == "?":
            out.append("[^/]")
            i += 1
        elif c == "[":
            k = pat.index("]", i + 1)
            body = pat[i + 1:k]
            out.append("[" + body + "]")
            i = k + 1
        elif c == "{":
            k = pat.index("}", i)
            out.append("(?:" + "|".join(_tr(p) for p in pat[i + 1:k].split(",")) + ")")
            i = k + 1
        else:
            out.append(re.escape(c))
            i += 1
    return "".join(out)


def translate(pattern: str) -> str:
    """Regex source that matches a whole path when used with re.fullmatch."""
    return _tr(pattern)


def match(pattern: str, path: str) -> bool:
    return re.fullmatch(translate(pattern), path, re.S) is not None


def ignored(lines: list[str], path: str, is_dir: bool = False) -> bool:
    """Whether an ignore file made of LINES ignores PATH (a file, or a directory when IS_DIR)."""
    hit = False
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("!"):
            if match(line[1:], path):
                hit = False
        elif match(line, path):
            hit = True
    return hit
