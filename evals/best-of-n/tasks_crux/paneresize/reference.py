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
    if not 0 <= divider <= len(sizes) - 2:
        raise IndexError(divider)
    locked = set(locked)
    n = len(sizes)
    out = list(sizes)
    tops = [None] * n if maxs is None else list(maxs)
    if delta > 0:
        grow = [i for i in range(divider, -1, -1) if i not in locked]
        give = [i for i in range(divider + 1, n) if i not in locked]
    elif delta < 0:
        grow = [i for i in range(divider + 1, n) if i not in locked]
        give = [i for i in range(divider, -1, -1) if i not in locked]
    else:
        return out
    can_give = sum(max(0, out[i] - mins[i]) for i in give)
    if any(tops[i] is None for i in grow):
        can_grow = can_give
    else:
        can_grow = sum(max(0, tops[i] - out[i]) for i in grow)
    amount = min(abs(delta), can_give, can_grow)
    _take(out, mins, give, amount)
    _put(out, tops, grow, amount)
    return out


def fit(sizes: list[int], mins: list[int], total: int, locked=(), maxs=None) -> list[int]:
    """Resize the row to TOTAL cells; the result always sums to TOTAL. Growing: the last unlocked pane takes the
    difference up to its maximum, then the one before it, and so on backwards; what no unlocked pane can take
    (all at their maximums) goes to the last unlocked pane anyway. Shrinking: unlocked panes give cells from the last
    backwards, each down to its minimum. If that is not enough, every unlocked pane is first set to its minimum,
    then unlocked panes give from the last backwards down to 0, and only then locked panes, from the last backwards,
    down to 0. With every pane locked, growing goes to the last pane."""
    locked = set(locked)
    n = len(sizes)
    out = list(sizes)
    tops = [None] * n if maxs is None else list(maxs)
    back = [i for i in range(n - 1, -1, -1) if i not in locked]
    diff = total - sum(out)
    if diff >= 0:
        if not back:
            out[n - 1] += diff
            return out
        diff -= _put(out, tops, back, diff)
        out[back[0]] += diff
        return out
    need = -diff
    trial = list(out)
    if _take(trial, mins, back, need) == need:
        return trial
    for i in back:
        out[i] = mins[i]
    zeros = [0] * n
    need = sum(out) - total
    need -= _take(out, zeros, back, need)
    _take(out, zeros, [i for i in range(n - 1, -1, -1) if i in locked], need)
    return out


def _take(out: list[int], floors: list[int], order, want: int) -> int:
    """Take up to WANT cells from panes in ORDER, each down to its floor. Returns the cells taken."""
    got = 0
    for i in order:
        if got >= want:
            break
        spare = out[i] - floors[i]
        if spare <= 0:
            continue
        t = min(spare, want - got)
        out[i] -= t
        got += t
    return got


def _put(out: list[int], tops: list, order, want: int) -> int:
    """Give up to WANT cells to panes in ORDER, each up to its maximum (None: unbounded). Returns the cells given."""
    got = 0
    for i in order:
        if got >= want:
            break
        room = want - got if tops[i] is None else min(tops[i] - out[i], want - got)
        if room <= 0:
            continue
        out[i] += room
        got += room
    return got
