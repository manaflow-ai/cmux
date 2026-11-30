"""Guess a CSV-ish dialect from a sample, for cmux's paste-as-table: sniff(text) -> Dialect, rows(text) -> lists."""
from __future__ import annotations

import re
from dataclasses import dataclass

CANDIDATES = (",", "\t", ";", "|")


class SniffError(ValueError):
    pass


@dataclass(frozen=True)
class Dialect:
    delimiter: str
    quote: str | None
    header: bool


def _lines(text: str, quote: str | None = None) -> list[str]:
    """Records: physical lines, except that a line break inside a quoted field (by `quote`) stays in the record."""
    phys = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out, cur, open_ = [], None, False
    for ln in phys:
        cur = ln if cur is None else cur + "\n" + ln
        if quote:
            open_ = _still_open(cur, quote)
        if not open_:
            if cur.strip():
                out.append(cur)
            cur = None
    if cur is not None and cur.strip():
        out.append(cur)
    return out


def _still_open(rec: str, quote: str) -> bool:
    inq, i = False, 0
    fields_start = True
    while i < len(rec):
        c = rec[i]
        if c == quote and (inq or fields_start):
            if inq and i + 1 < len(rec) and rec[i + 1] == quote:
                i += 2
                continue
            inq = not inq
        if not inq:
            fields_start = c in CANDIDATES or (fields_start and c in " \t")
        i += 1
    return inq


def split(line: str, delim: str, quote: str | None) -> list[str]:
    """Fields of one line; a quoted field may contain the delimiter, and a doubled quote inside it is one quote."""
    out, cur, i, inq, n = [], [], 0, False, len(line)
    while i < n:
        c = line[i]
        if quote and c == quote and (inq or not "".join(cur).strip()):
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
            norm = ln.strip()
            for d in CANDIDATES:
                norm = re.sub(rf"[ \t]*{re.escape(d)}[ \t]*", d, norm)
            for d in CANDIDATES:
                if (norm.startswith(q) or f"{d}{q}" in norm) and (norm.endswith(q) or f"{q}{d}" in norm):
                    return q
    return None


def _number(s: str) -> bool:
    try:
        float(s.strip())
        return True
    except ValueError:
        return False


def sniff(text: str) -> Dialect:
    phys = _lines(text)
    if not phys:
        raise SniffError("empty sample")
    quote = _quote_of(phys[:20])
    lines = _lines(text, quote)[:20]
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
    out = [[f.strip() for f in split(ln, d.delimiter, d.quote)] for ln in _lines(text, d.quote)]
    width = len(out[0]) if out else 0
    out = [r + [""] * (width - len(r)) for r in out]
    return out[1:] if d.header else out
