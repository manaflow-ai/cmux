"""Pane widths for one row of a split layout.

`drag` moves a divider the user is dragging; `fit` follows a window resize. Widths are in terminal cells and
`mins[i]` is the smallest width pane i should be given.
"""
from __future__ import annotations


def _take(out: list[int], floors: list[int], order, want: int) -> int:
    """Take up to `want` cells from panes in `order`, each down to its floor. Returns the cells taken."""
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


def drag(sizes: list[int], mins: list[int], divider: int, delta: int, locked=()) -> list[int]:
    if not 0 <= divider <= len(sizes) - 2:
        raise IndexError(divider)
    locked = set(locked)
    out = list(sizes)
    if delta > 0:
        grow = next((i for i in range(divider, -1, -1) if i not in locked), None)
        give = [i for i in range(divider + 1, len(out)) if i not in locked]
    elif delta < 0:
        grow = next((i for i in range(divider + 1, len(out)) if i not in locked), None)
        give = [i for i in range(divider, -1, -1) if i not in locked]
    else:
        return out
    if grow is None:
        return out
    out[grow] += _take(out, mins, give, abs(delta))
    return out


def fit(sizes: list[int], mins: list[int], total: int, locked=()) -> list[int]:
    locked = set(locked)
    n = len(sizes)
    out = list(sizes)
    free = [i for i in range(n) if i not in locked]
    back = [i for i in range(n - 1, -1, -1) if i not in locked]
    diff = total - sum(out)
    if diff >= 0:
        out[free[-1] if free else n - 1] += diff
        return out
    zeros = [0] * n
    if sum(mins[i] for i in free) + sum(out[i] for i in locked) <= total:
        _take(out, mins, back, -diff)
        return out
    for i in free:
        out[i] = mins[i]
    need = sum(out) - total
    need -= _take(out, zeros, back, need)
    _take(out, zeros, [i for i in range(n - 1, -1, -1) if i in locked], need)
    return out
