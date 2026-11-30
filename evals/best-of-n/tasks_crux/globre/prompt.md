Fix `globre.py`, which compiles the shell-style globs in cmux's watcher config to regexes. `match(pattern, path)`
is true when the pattern matches the whole `/`-separated path; `translate(pattern)` returns the regex source that
`match` uses with `re.fullmatch`. Keep the public API as it is.

Bug report: `match("src/**/*.rs", "src/main.rs")` is False; it should be True.

Contract:
- `*` matches any run of characters (maybe none) except `/`; `?` matches one character except `/`.
- `**` that makes up a whole segment (only stars between slashes or the pattern's ends) matches zero or more whole
  segments: `a/**/b` matches `a/b` and `a/x/y/b`; `**/c` matches `c` and `x/c`; `a/**` matches `a/x` and `a/x/y`.
  `**` inside a segment (`a**b`) is the same as `*`.
- `[...]` matches one character from the set, with ranges like `a-z`; `[!...]` or `[^...]` negates it. A `]`
  right after the `[` (or after the `!`/`^`) is a literal member. A class never matches `/`. A `[` with no closing
  `]` is a literal `[`.
- `{a,b,c}` matches any one of the comma-separated alternatives, each itself a glob; groups nest
  (`{a,b{1,2}}`). A `{` with no matching `}`, or a group with no top-level comma, is literal text.
- `\` makes the next character literal (`\*`, `\{`, `\\`). Every other character matches itself, regex
  metacharacters included (`.`, `+`, `(`, `$`, ...).
- Hidden files: at the start of a path segment, `*`, `?`, a class and `**` never match a leading `.`; a pattern
  segment that starts with a literal `.` (like `.*` or `.git/**`) can.
- Anchoring: a pattern with no `/` in it matches the last segment at any depth (`*.py` matches `a.py` and
  `d/e/a.py`). A pattern that starts with `/` is anchored at the root, the `/` itself dropped (`/build` matches
  `build`, not `x/build`). A pattern that ends with `/` matches only paths inside such a directory (`build/` matches
  `build/x` and `build/x/y`, not `build`); this applies after the other two rules (`/out/` is anchored, `out/`
  is not special-cased as slash-free since it contains a `/`).
- Inside `[...]`, `\` makes the next character a literal member (`[\]]` is the set of `]`, `[a\-z]` is `a`, `-`,
  `z`).

`ignored(lines, path, is_dir=False)` reads an ignore file (a list of its lines) and says whether it ignores `path`
(a directory when `is_dir`):
- Trailing spaces are cut unless escaped (`a\ ` keeps one space, as a literal). Then blank lines and lines starting
  with `#` are skipped. A leading `!` negates the rule (it re-includes); a leading `\#` or `\!` is a literal `#`/`!`.
- Each remaining rule is a glob with the anchoring rules above, except a trailing `/`: here it means the rule matches
  only directories (`build/` matches the directory `build` itself, and through the next rule everything in it).
- A path is ignored when the last rule that matches it is not negated. But a path inside an ignored directory is
  ignored whatever later rules say: check each parent directory (`a`, then `a/b`, ... as directories) first, and if
  one is ignored, so is the path (`dist/` then `!dist/keep.txt` still ignores `dist/keep.txt`; `dist/*` then
  `!dist/keep.txt` does not).
