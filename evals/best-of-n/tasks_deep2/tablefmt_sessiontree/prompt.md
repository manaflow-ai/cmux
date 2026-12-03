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

## `sessiontree.py`

Fix the session tree in `sessiontree.py`.

Bug report: "Under `work` I had two sessions, `Tests` and `build`. I renamed `build` to `tests` and it went through,
so now `work` has two children with the same name. Creating a second `tests` there is refused, as it should be."

Contract. Sibling sessions never share a name, where names are compared case-insensitively (`str.casefold`); root
sessions are siblings of each other. A session never becomes its own ancestor. Every public call either succeeds
completely or raises `SessionError` and leaves the tree unchanged. Path lookup (`find`) matches names the same way
uniqueness compares them. `close(sid)` removes the session and all of its descendants and returns every closed id
(in no particular order). A session may be renamed to a different spelling of its own name. Sessions can have many siblings: `create`, `rename`, `move` and `find` must take time independent of the
number of siblings (a parent with tens of thousands of children stays fast), and `close` time proportional to the
number of sessions it closes.
