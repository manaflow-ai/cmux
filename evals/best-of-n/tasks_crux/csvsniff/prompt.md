Fix `csvsniff.py`, which guesses the dialect of text pasted into cmux so it can be shown as a table. Keep the
public API as it is (`sniff`, `rows`, `split`, `Dialect`, `SniffError`).

Bug report: pasting `name,note\nann,"hi; there"\nbob,"a;b;c"` was split on `;`, not `,`.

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
