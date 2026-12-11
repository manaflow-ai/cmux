## `cursorpage.py`

Fix the pagination in `cursorpage.py`, the cursor paging behind our activity feed API.

Bug report: a bulk import wrote 40 events with the same `ts`. Paging through the feed 10 at a time, the second page
jumped straight to the first event with a later `ts`: 30 of the imported events never showed up in the client.

Contract:
- The feed order is ascending by the sort field, and records with equal sort values are ordered by `id` (ids are
  unique and comparable). Every record therefore has one position, and a cursor names the gap right after
  (`next_cursor`, passed back as `after=`) or right before (`prev_cursor`, passed back as `before=`) a record's
  position. A cursor stays valid when records are inserted or deleted, including the record it was made from.
- `after=c` returns the first `limit` records after that gap; `before=c` returns the last `limit` records before
  it, still in ascending order.
- In the records given to the call, `next_cursor` is `None` exactly when no record comes after the page's last
  item, and `prev_cursor` is `None` exactly when no record comes before its first item. An empty page has both `None`.
- Cursors stay opaque strings; keep the public API as it is.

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
