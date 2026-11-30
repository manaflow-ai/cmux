"""Guess a CSV-ish dialect from a sample, for cmux's paste-as-table: sniff(text) -> Dialect, rows(text) -> lists."""
from __future__ import annotations

from dataclasses import dataclass

CANDIDATES = (",", "\t", ";", "|")


class SniffError(ValueError):
    pass


@dataclass(frozen=True)
class Dialect:
    delimiter: str
    quote: str | None
    header: bool


def _lines(text: str) -> list[str]:
    return text.split("\n")


def split(line: str, delim: str, quote: str | None) -> list[str]:
    """Fields of one line; a quoted field may contain the delimiter."""
    out, cur, inq = [], [], False
    for c in line:
        if quote and c == quote:
            inq = not inq
        elif c == delim and not inq:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(c)
    out.append("".join(cur))
    return out


def _quote_of(lines: list[str]) -> str | None:
    return '"' if any('"' in ln for ln in lines) else None


def _number(s: str) -> bool:
    return s.strip().isdigit()


def sniff(text: str) -> Dialect:
    lines = _lines(text)[:20]
    quote = _quote_of(lines)
    best = None
    for d in CANDIDATES:
        counts = [len(split(ln, d, quote)) for ln in lines]
        n = sum(c == counts[0] for c in counts)
        if best is None or n > best[0]:
            best = (n, d)
    delim = best[1]
    first = split(lines[0], delim, quote)
    second = split(lines[1], delim, quote) if len(lines) > 1 else first
    header = any(_number(b) and not _number(a) for a, b in zip(first, second))
    return Dialect(delim, quote, header)


def rows(text: str, dialect: Dialect | None = None) -> list[list[str]]:
    d = dialect or sniff(text)
    out = [split(ln, d.delimiter, d.quote) for ln in _lines(text)]
    return out[1:] if d.header else out
