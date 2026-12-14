## `tablefmt.py`

Fix the column layout in `tablefmt.py`, the table renderer behind `cmux ls` and `cmux agents`.

Bug report: "`cmux agents` lines up fine until somebody names a workspace in Japanese. With a row named
`日本語の作業`, the STATUS column on that row starts four cells to the right of the STATUS header, and every column
after it is pushed over too."

Contract: a column's width, a cell's width and every width argument are terminal cells as `text_width` counts them
(wide and fullwidth characters take 2, combining marks 0), never code points. In a rendered table every line places
each column at the same cell offset: before stripping trailing spaces each cell takes exactly its column's width,
padded per its alignment. A cell wider than its column is shown as its longest prefix that, followed by `…`, fits
the column; if a wide character does not fit, the cell is padded to the column width like any short cell. Behavior
that does not depend on how width is measured (alignment rules, None cells, the rule line, stripped trailing spaces,
`max_width`) stays as it is.

Rendering stays linear in the size of the input: a 30,000-row listing that also holds one 200,000-character cell
renders with `max_width=24` in under 2.5 s.

## `rangemerge.py`

Fix `rangemerge.py`, the style-run map behind terminal lines and chat messages.

Bug report: "A minified one-line JSON log with syntax highlighting has about 100,000 style runs. Moving the mouse
along it pegs a core: every hover asks `get` for the style under the cursor, and building the line was already
slow."

Contract: everything the docstrings say holds after any sequence of calls, in particular that `spans()` returns
maximal runs (two runs that touch never share a value), sorted and half-open, and that `insert` grows the run
just before the insertion point. `get` costs O(log n) for n runs, and `set` costs O(log n) plus the number of runs
it overlaps or touches (amortized; moving list items with one slice assignment counts as cheap): painting 100,000
runs one after another from left to right and then making 100,000 `get` calls takes under 1 s in total.
`insert`, `delete` and `values_in` may stay linear.
