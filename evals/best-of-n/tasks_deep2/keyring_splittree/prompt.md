## `keyring.py`

Fix unset values in the layered settings resolver, `keyring.py`.

Bug report: "My user settings have `"terminal": {"font": {"family": "Iosevka", "size": 14}}`. A workspace file with
`"terminal": {"font": {"size": null}}` should leave me at 14 (null means the workspace does not set it), but
`get("terminal.font.size")` returns None. A null at the top level, like `"theme": null`, already works."

Contract. In every layer, an object member whose value is null is unset: it is as if the layer did not contain that
key at all, at any depth, wherever the object sits. A key that no layer sets is absent from the resolved settings
(`get` returns its default, `as_dict` does not contain it). An object a layer does set stays, even when every
member is unset: `{"y": {"z": null}}` with nothing below sets `y` to `{}`. An environment variable set to the empty
string is unset in the same way. Items of a keyed list that match by id merge exactly as two objects merge. Everything else
the module docstring and the docstrings of `Settings` describe stays as it is.

## `splittree.py`

Fix the pane split tree in `splittree.py`.

Bug report: "I split pane `a` to the right (got `b`), then split `b` to the right (got `c`): three panes, 50/25/25,
fine. Then I asked for `c` to take half the window with `resize("c", 0.5)` and it only took half of the right half.
All three panes sit side by side, so they should be one row of siblings."

Contract. After every public call the tree is normalized: every split has at least two children, its ratios are
positive and sum to 1, and no split has a child split of the same orientation (those panes are direct children of
the outer split, each keeping its share of the window). `split(pane, o, new)` places `new` right after `pane` and
gives each of them half of `pane`'s share; nothing else changes size. `close(pane)` gives the closed pane's whole share
to one sibling, the one that followed it in its split (the one before it when it was the last child), and no other
size changes; a split left with one child is replaced by that child, which takes over
the split's share. Focus changes only when `split` focuses the new pane, or when the focused pane is closed: then it
moves to the pane that followed it in `leaves()` order, or the one before it if it was last. `snapshot()`,
`layout()`, `swap()` and `resize()` keep their documented behavior.
