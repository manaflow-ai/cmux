## `ansiwrap.py`

Fix the width handling in `ansiwrap.py`, the text helpers behind the status bar and the agent transcript pane.

Bug report: "The right-hand column of the session list is ragged. Session names come in coloured
(`\x1b[32mmain\x1b[0m`) and `pad(name, 20)` gives back something that only takes 11 cells on screen, so everything
after it shifts left. Names in Japanese are off the other way."

Contract: every width this module takes or reports is in terminal cells, as `display_width` counts them: escape
sequences (as `ANSI_RE` matches them) take no cells, a character takes `char_width(ch)` cells (2 for East Asian wide
and fullwidth characters). No function may cut through an escape sequence or emit only part of a wide character, and
none drops an escape sequence of its input: shortening text removes visible characters only. Each function keeps its
documented behavior (alignment, ellipsis, greedy wrapping, the `ValueError`) with widths measured this way; a result
that is documented to fit `width` cells never takes more.

`wrap` and `truncate` take time linear in the length of their input. A pasted log line of 370,000 characters (a
240,000-character base64 blob with no spaces and a colour change every 40 characters, followed by 20,000 short
words) wraps at width 120 and truncates to 100 cells in under 1 s.

## `globmatch.py`

Fix the ignore matching in `globmatch.py`, the gitignore-style rules behind the file tree, quick-open and the
agent's file watcher.

Bug report: "Our monorepo's `.cmuxignore` has `build/`. The top-level `build` directory disappears from the file
tree, but `packages/app/build` is still there, and quick-open keeps offering its 4,000 generated files."

Contract: `IgnoreRules` answers exactly as git would for the same patterns in a top-level `.gitignore`, for the
features the module docstring lists, and those rules are precise as written there: for instance a trailing `/`
only limits a pattern to directories and never by itself makes it relative to the root, and `/**/` also matches
zero directories. `ignored(path, is_dir)` and `filter_paths` must agree on every path, for files and directories
at any depth, whether or not the caller also asks about the path's parent directories.

A second report: "The file watcher pegs a core and stalls when someone adds a pattern like `*a*a*a*a*a*b` or
`**/a/**/a/**/b`." Matching must not backtrack exponentially: one `ignored` call costs at most a polynomial in the
pattern and path lengths, so checking 200 paths about 60 characters long or 35 directories deep against such
patterns finish in well under 1.5 s. Matching stays case-sensitive, a `*` in the middle of a segment (`a**b`) is
an ordinary `*`, and `*` matches names that start with a dot.
