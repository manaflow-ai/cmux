"""Pane widths for one row of a split layout.

`drag` moves a divider the user is dragging; `fit` follows a window resize. Widths are in terminal cells and
`mins[i]` is the smallest width pane i should be given.
"""
from __future__ import annotations


def drag(sizes: list[int], mins: list[int], divider: int, delta: int, locked=()) -> list[int]:
    out = list(sizes)
    out[divider] += delta
    out[divider + 1] -= delta
    return out


def fit(sizes: list[int], mins: list[int], total: int, locked=()) -> list[int]:
    out = list(sizes)
    diff = total - sum(out)
    out[-1] += diff
    return out
