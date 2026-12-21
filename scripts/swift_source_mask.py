"""Hide Swift comments and string contents while preserving source offsets."""

import re

_STRING_START = re.compile(r'(\#*)("""|")')
_TOP_TOKEN = re.compile(r'//|/\*|(\#*)("""|")')
_BLOCK_COMMENT_TOK = re.compile(r'/\*|\*/')
_INTERP_TOKEN = re.compile(r'//|/\*|[()]|(\#*)("""|")')
_NON_NEWLINE = re.compile(r'[^\n]')
_STRING_SCAN_CACHE: dict[tuple[str, str], re.Pattern[str]] = {}


def _comment_end(source, index):
    if source.startswith("//", index):
        end = source.find("\n", index)
        return len(source) if end < 0 else end
    depth = 1
    index += 2
    n = len(source)
    while index < n and depth:
        match = _BLOCK_COMMENT_TOK.search(source, index)
        if match is None:
            return n
        if match.group(0) == "/*":
            depth += 1
        else:
            depth -= 1
        index = match.end()
    return index


def _interpolation_end(source, index):
    depth = 1
    n = len(source)
    while index < n and depth:
        match = _INTERP_TOKEN.search(source, index)
        if match is None:
            return n
        tok = match.group(0)
        if tok in ("//", "/*"):
            index = _comment_end(source, match.start())
        elif tok == "(":
            depth += 1
            index = match.end()
        elif tok == ")":
            depth -= 1
            index = match.end()
        else:
            index = _string_end(source, match)
    return index


def _string_end(source, literal):
    hashes, quotes = literal.groups()
    index = literal.end()
    closing = quotes + hashes
    escape = "\\" + hashes
    key = (escape, closing)
    scan = _STRING_SCAN_CACHE.get(key)
    if scan is None:
        scan = re.compile(f"{re.escape(escape)}|{re.escape(closing)}")
        _STRING_SCAN_CACHE[key] = scan
    n = len(source)
    while index < n:
        match = scan.search(source, index)
        if match is None:
            return n
        if match.group(0) == escape:
            index = match.end()
            if source.startswith("(", index):
                index = _interpolation_end(source, index + 1)
            else:
                index += 1
        else:
            return match.end()
    return min(index, n)


def mask_swift_source(source):
    n = len(source)
    parts = []
    last = 0
    index = 0
    while index < n:
        match = _TOP_TOKEN.search(source, index)
        if match is None:
            break
        start = match.start()
        tok = match.group(0)
        if tok in ("//", "/*"):
            end = _comment_end(source, start)
        else:
            end = _string_end(source, match)
        parts.append(source[last:start])
        chunk = source[start:end]
        if "\n" in chunk:
            parts.append(_NON_NEWLINE.sub(" ", chunk))
        else:
            parts.append(" " * (end - start))
        last = index = end
    if last == 0:
        return source
    parts.append(source[last:])
    return "".join(parts)
