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


def drag(sizes: list[int], mins: list[int], divider: int, delta: int) -> list[int]:
    if not 0 <= divider <= len(sizes) - 2:
        raise IndexError(divider)
    out = list(sizes)
    if delta > 0:
        got = _take(out, mins, range(divider + 1, len(out)), delta)
        out[divider] += got
    elif delta < 0:
        got = _take(out, mins, range(divider, -1, -1), -delta)
        out[divider + 1] += got
    return out


def fit(sizes: list[int], mins: list[int], total: int) -> list[int]:
    out = list(sizes)
    diff = total - sum(out)
    if diff >= 0:
        out[-1] += diff
        return out
    if sum(mins) <= total:
        _take(out, mins, range(len(out) - 1, -1, -1), -diff)
        # panes already under their minimum keep their width; the rest gave down to their minimum
        return out
    out = list(mins)
    _take(out, [0] * len(out), range(len(out) - 1, -1, -1), sum(out) - total)
    return out
