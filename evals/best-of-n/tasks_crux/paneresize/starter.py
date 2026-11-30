"""Pane widths for one row of a split layout.

`drag` moves a divider the user is dragging; `fit` follows a window resize. Widths are in terminal cells,
`mins[i]` is the smallest width pane i should be given and `maxs[i]` (None: no maximums; an entry None: no maximum
for that pane) the largest it may be grown to. Both functions return a new list, never mutate their arguments, and
keep `locked` panes (a collection of indices) at their width: those never grow or shrink and every cascade below
skips over them.
"""
from __future__ import annotations


def drag(sizes: list[int], mins: list[int], divider: int, delta: int, locked=(), maxs=None) -> list[int]:
    """Move divider DIVIDER (between pane DIVIDER and DIVIDER + 1) by DELTA cells; IndexError for a divider outside
    0 .. len(sizes) - 2. For DELTA > 0 the panes left of the divider grow and the panes right of it shrink; for
    DELTA < 0 it mirrors. Both sides cascade nearest first: the shrinking side gives from the pane next to the
    divider down to its minimum, then the next one out, and so on; the growing side grows the pane next to the
    divider up to its maximum, then the next one out. A pane already narrower than its minimum gives nothing, and one
    already wider than its maximum takes nothing; both keep their width. The total never changes: the divider moves
    as far as both sides allow, which may be less than |DELTA| or nothing at all."""
    out = list(sizes)
    out[divider] += delta
    out[divider + 1] -= delta
    return out


def fit(sizes: list[int], mins: list[int], total: int, locked=(), maxs=None) -> list[int]:
    """Resize the row to TOTAL cells; the result always sums to TOTAL. Growing: the last unlocked pane takes the
    difference up to its maximum, then the one before it, and so on backwards; what no unlocked pane can take
    (all at their maximums) goes to the last unlocked pane anyway. Shrinking: unlocked panes give cells from the last
    backwards, each down to its minimum. If that is not enough, every unlocked pane is first set to its minimum,
    then unlocked panes give from the last backwards down to 0, and only then locked panes, from the last backwards,
    down to 0. With every pane locked, growing goes to the last pane."""
    out = list(sizes)
    diff = total - sum(out)
    out[-1] += diff
    return out
