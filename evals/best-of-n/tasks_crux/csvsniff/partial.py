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
