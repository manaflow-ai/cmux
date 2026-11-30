"""Guess a CSV-ish dialect from a sample, for cmux's paste-as-table: sniff(text) -> Dialect, rows(text) -> lists.

Contract:
- Lines: `\r\n`, `\r` and `\n` all end a line; blank (whitespace-only) lines are ignored everywhere. `sniff` looks
  at the first 20 non-blank lines. No non-blank line raises `SniffError`.
- Records: a line break inside a quoted field (once the quote is known) does not end the record; the field keeps
  the `\n` (any line ending inside it becomes `\n`), and blank lines inside it are kept. Everything below that says
  "line" means record; the 20-line sample is 20 records. (The quote itself is guessed from physical lines.)
- Quote: `"` if some line has a field that starts and ends with `"` (a field starts at the line start or right
  after one of the candidate delimiters, and ends at the line end or right before one; spaces and tabs around a
  delimiter or at the line's ends don't count, so `a, "b"` has a quoted field); else `'` by the same test;
  else `None`. A quote character opens a quoted field only where the field's text so far is empty or whitespace; elsewhere
  (`it's`, `5" pipe`) it is ordinary text. Within a quoted field the delimiter is text, and a doubled quote (`""`) is
  one quote character.
- Delimiter: among `,` `\t` `;` `|`, split every sampled line (honouring the quote). Skip a delimiter that gives the
  first line fewer than 2 fields. Pick the one for which the most lines have the same field count as the first
  line; ties go to more fields on the first line, then to the earlier delimiter in that list. If none is left,
  raise `SniffError`.
- Header: true when there are at least 2 lines and some column's values on every later line (that has the column)
  parse as numbers (`float()` after stripping: `-1.5`, `2e3` count) while the first line's value in that column
  does not.
- `rows(text, dialect=None)` returns the fields of every non-blank line (sniffing when no dialect is given), each
  field stripped of surrounding whitespace, with quotes removed, and without the header line when there is one. Every row has the first record's field
  count: shorter rows are padded with `""`, longer rows keep their extra fields.
- Before anything else: a leading UTF-8 BOM (`\ufeff`) is dropped, and if the first non-blank line is exactly
  `sep=X` (X one character, nothing else on the line), X is the delimiter (no guessing, even for a 1-field first
  line) and that line is not a record, for `sniff` and for `rows` (with a given dialect too, whose delimiter wins).
- Trailing delimiter: when EVERY record `rows` returns (header included) ends with an unquoted empty last field, i.e.
  the record ends with the delimiter (spaces and tabs after it aside), that last field is dropped from every row
  before padding. A quoted empty field (`""`) at the end is a real field.
"""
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


def _prep(text: str) -> tuple[str, str | None]:
    """Drop a leading BOM and a `sep=X` hint line; return the rest and X (or None)."""
    text = text.removeprefix("\ufeff")
    phys = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    for i, ln in enumerate(phys):
        if not ln.strip():
            continue
        m = re.fullmatch(r"sep=(.)", ln)
        if m:
            return "\n".join(phys[:i] + phys[i + 1:]), m.group(1)
        break
    return text, None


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
    text, forced = _prep(text)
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
    if forced is not None:
        best = (None, forced)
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
    text, _ = _prep(text)
    recs = _lines(text, d.quote)
    out = [[f.strip() for f in split(ln, d.delimiter, d.quote)] for ln in recs]
    if recs and all(len(r) > 1 and r[-1] == "" and ln.rstrip(" \t").endswith(d.delimiter) for r, ln in zip(out, recs)):
        out = [r[:-1] for r in out]
    width = len(out[0]) if out else 0
    out = [r + [""] * (width - len(r)) for r in out]
    return out[1:] if d.header else out
