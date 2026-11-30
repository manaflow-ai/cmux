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
- Any other line raises `ParseError` whose `lineno` is its 1-based line number.
