## `hunkapply.py`

Fix `apply` in `hunkapply.py`, which applies model-written unified diffs to files that may have drifted since the
model read them.

Bug report: a patch had two hunks. The first added three import lines at the top of the file; the second changed
`return None` to `return 0` in `b()`. The result changed the `return None` in `a()`, a few lines above, instead.

Contract:
- A header `@@ -a,b +c,d @@` says the hunk's old lines (context and `-` lines, `b` of them) start at line `a`
  (1-based) of the original file and its new lines (context and `+`) number `d`. A count left out of the header
  means 1. With `b` = 0 the hunk inserts its lines after line `a` (`a` = 0 inserts at the top).
- Hunks apply in order, each to the result of the ones before it. A hunk is expected at its header position moved
  by everything the earlier hunks did: for each earlier hunk, the lines it added minus the lines it removed, plus the
  drift at which it was found (found position minus the position it was expected at).
- The search tries the expected position, then 1 line before it, 1 after, 2 before, 2 after, and so on up to
  `max_offset`; the first position where the hunk's old lines match exactly wins. A hunk never matches at a position
  that overlaps lines an earlier hunk wrote, or lies before them. No match raises `HunkFailed` with that hunk's
  0-based `index`.
- Keep the public API as it is.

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
