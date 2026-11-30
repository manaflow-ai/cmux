Fix `inilite.py`, the INI reader for cmux profile files.

Bug report: a profile had `font = "Iosevka ; Term"   ; the wide one`. `get(conf, "terminal", "font")` returned
`"Iosevka` (with the quote) instead of `Iosevka ; Term`.

Contract (`parse(text)` returns `{section: {key: value}}`, all values `str`; keep the public API as it is):
- `[name]` starts a section (name stripped; empty name is a `ParseError`). A header seen twice merges into the same
  section. Keys before any header go in section `""`. Section names are case-sensitive.
- `key = value` or `key: value`: the separator is whichever of `=` and `:` comes first on the line. Key and value
  are stripped. Keys are case-insensitive: stored lowercased, and `get` looks them up case-insensitively. A key set
  twice in a section keeps the last value.
- A line whose first non-space character is `#` or `;` is a comment. An inline comment starts at a `#` or `;` that
  is preceded by a space or tab and is not inside double quotes; it and the whitespace before it are dropped. So
  `color = #fff` keeps `#fff`.
- A value wrapped in double quotes loses the quotes; inside them `\"`, `\\` and `\n` are escapes (quote, backslash,
  newline); any other backslash stays as it is.
- An indented non-blank line right after a key line (or after another such continuation) continues that key's
  value: the value gets a `"\n"` plus the stripped line (with its inline comment dropped). A blank line ends a value.
- Interpolation, after unquoting: `${key}` is the value of `key` in the same section, `${section:key}` the value in
  another section (the last `:` splits them; `${:key}` is section `""`), references resolve recursively, and `$$`
  is a literal `$`. A missing key or a reference cycle raises `InterpolationError`.
- Section `""` holds defaults: a key missing from a section falls back to section `""`, both for `get` and for a
  `${key}` or `${section:key}` reference. `parse`'s result still lists only the keys written in each section.
- A header line may carry an inline comment (`[pane]  # sizes`).
- A value (after its inline comment is dropped) that ends in a single `\` joins the next line: the `\` is removed
  and the next line, stripped and with its inline comment dropped, is appended with no separator, whatever its
  indentation, even if it is blank. A value ending in `\\` does not join (the backslashes stay).
- Any other line raises `ParseError` whose `lineno` is its 1-based line number.
