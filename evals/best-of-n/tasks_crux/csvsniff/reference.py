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
    return [ln for ln in text.replace("\r\n", "\n").replace("\r", "\n").split("\n") if ln.strip()]


def split(line: str, delim: str, quote: str | None) -> list[str]:
    """Fields of one line; a quoted field may contain the delimiter, and a doubled quote inside it is one quote."""
    out, cur, i, inq, n = [], [], 0, False, len(line)
    while i < n:
        c = line[i]
        if quote and c == quote:
            if inq and i + 1 < n and line[i + 1] == quote:
                cur.append(quote)
                i += 2
                continue
            inq = not inq
        elif c == delim and not inq:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur))
    return out


def _quote_of(lines: list[str]) -> str | None:
    for q in ('"', "'"):
        for ln in lines:
            for d in CANDIDATES:
                if (ln.startswith(q) or f"{d}{q}" in ln) and (ln.endswith(q) or f"{q}{d}" in ln):
                    return q
    return None


def _number(s: str) -> bool:
    try:
        float(s.strip())
        return True
    except ValueError:
        return False


def sniff(text: str) -> Dialect:
    lines = _lines(text)[:20]
    if not lines:
        raise SniffError("empty sample")
    quote = _quote_of(lines)
    best = None
    for rank, d in enumerate(CANDIDATES):
        counts = [len(split(ln, d, quote)) for ln in lines]
        if counts[0] < 2:
            continue
        consistent = sum(c == counts[0] for c in counts)
        key = (consistent, counts[0], -rank)
        if best is None or key > best[0]:
            best = (key, d)
    if best is None:
        raise SniffError("no delimiter splits the first line")
    delim = best[1]
    header = False
    if len(lines) > 1:
        first = split(lines[0], delim, quote)
        rest = [split(ln, delim, quote) for ln in lines[1:]]
        for col in range(len(first)):
            vals = [r[col] for r in rest if col < len(r)]
            if vals and all(_number(v) for v in vals) and not _number(first[col]):
                header = True
                break
    return Dialect(delim, quote, header)


def rows(text: str, dialect: Dialect | None = None) -> list[list[str]]:
    d = dialect or sniff(text)
    out = [[f.strip() for f in split(ln, d.delimiter, d.quote)] for ln in _lines(text)]
    return out[1:] if d.header else out
