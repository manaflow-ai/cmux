Fix `drag` and `fit` in `paneresize.py`, which size the panes of one row of a split (widths in cells).

Bug report: "Three panes 30/10/40 with minimum width 10. I dragged the first divider 25 cells right: the middle pane
went to -15 cells wide and the window got wider than the screen. Dragging it back left made the first pane 0 wide."

Contract (both functions take an optional `locked`, return a new list and never mutate their arguments; `mins[i]` is pane i's minimum):
- `drag(sizes, mins, divider, delta)` moves divider `divider` (between pane `divider` and pane `divider + 1`) by
  `delta` cells. For `delta > 0` the pane left of the divider grows and the panes right of it shrink, nearest first:
  pane `divider + 1` gives cells down to its minimum, then `divider + 2`, and so on. For `delta < 0` it mirrors:
  pane `divider + 1` grows and pane `divider`, then `divider - 1`, ... shrink, nearest first.
- The total never changes. When the shrinking side cannot give all of `|delta|`, the divider moves as far as it can.
- A pane already narrower than its minimum (after a window shrink) gives nothing and keeps its width.
- A `divider` outside `0 .. len(sizes) - 2` raises `IndexError`.
- `fit(sizes, mins, total)` resizes the row to `total` cells. Growing: the whole difference goes to the last pane.
  Shrinking: panes give cells from the last pane backwards, each down to its minimum. If the minimums alone exceed
  `total`, every pane is first set to its minimum, then panes give cells from the last pane backwards, each down to
  0, until the row fits. The result always sums to `total`.
- Locked panes (`locked`, a collection of indices, default empty) keep their width through `drag` and `fit`:
  they never grow or shrink, and the cascades above skip over them. In `drag`, the growing pane is the nearest
  unlocked pane on the growing side of the divider (pane `divider`, else `divider - 1`, ...; mirrored for
  `delta < 0`); with no unlocked pane on that side, nothing moves. In `fit`, "the last pane" means the last
  unlocked pane, and only when every pane is locked, or the unlocked panes are all at 0 and the row still does not
  fit, do locked panes give cells, from the last backwards, down to 0.
- Keep the public API as it is.
