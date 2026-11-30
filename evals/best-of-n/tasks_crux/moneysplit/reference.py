"""Split an amount of money (in integer minor units, e.g. cents) between parts by weight.

split(amount, weights, unit=1) -> list[int], one share per weight, summing to exactly `amount`.

Each share starts as the exact proportional share amount * w / total, rounded toward zero to a multiple of `unit`.
What is left over is handed out one `unit` at a time to the parts with the largest dropped remainder; ties go to
the larger weight, then to the earlier part. A negative amount splits as its absolute value would, every share
negated. A part with weight 0 always gets 0. Every share is a multiple of `unit`.

`weights` may also be a dict of name -> weight: the result is then a dict with the same keys in the same
order ("earlier" means earlier in that order). A weight may be a float: it counts as the decimal it prints as
(0.1 is exactly one tenth), so shares that are equal on paper tie, whatever binary floats would say. split_even and describe take what split takes.

split(..., cap=None): with a cap, no share's size (its absolute value) may exceed `cap`. Any part whose exact
share would exceed it is held at exactly `cap`, and the rest of the amount is re-split by exact share among the
other parts, again and again until no exact share exceeds `cap`; only then is anything rounded, as above (a part
held at the cap gets no leftover unit). A cap that is not a multiple of `unit`, below 0, or too small for the
parts with weight above 0 to hold the amount raises ValueError.

ValueError: an amount that is not a multiple of `unit`, a unit below 1, a negative weight, or weights that are
empty or all zero.
"""
from __future__ import annotations

from fractions import Fraction


def _check(amount: int, weights: list, unit: int) -> None:
    if unit < 1:
        raise ValueError("unit must be at least 1")
    if amount % unit:
        raise ValueError(f"amount {amount} is not a multiple of unit {unit}")
    if not weights:
        raise ValueError("no weights")
    if any(w < 0 for w in weights):
        raise ValueError("negative weight")
    if not any(w > 0 for w in weights):
        raise ValueError("all weights are zero")


def split(amount: int, weights, unit: int = 1, cap: int | None = None):
    if isinstance(weights, dict):
        return dict(zip(weights, split(amount, list(weights.values()), unit, cap)))
    _check(amount, weights, unit)
    sign = -1 if amount < 0 else 1
    units = abs(amount) // unit
    ws = [Fraction(str(w)) if isinstance(w, float) else Fraction(w) for w in weights]
    live = [i for i, w in enumerate(ws) if w > 0]
    held: set[int] = set()
    if cap is not None:
        if cap < 0 or cap % unit:
            raise ValueError(f"cap {cap} must be a non-negative multiple of unit {unit}")
        capu = cap // unit
        if capu * len(live) < units:
            raise ValueError(f"cap {cap} too small for {amount}")
    while True:
        free = [i for i in live if i not in held]
        rest = units - (capu * len(held) if held else 0)
        total = sum(ws[i] for i in free)
        exact = [Fraction(0)] * len(ws)
        for i in held:
            exact[i] = Fraction(capu)
        for i in free:
            exact[i] = Fraction(rest) * ws[i] / total
        over = [i for i in free if cap is not None and exact[i] > capu]
        if not over:
            break
        held.update(over)
    base = [int(e) for e in exact]  # toward zero; e >= 0 here
    left = units - sum(base)
    order = sorted((i for i in live if i not in held), key=lambda i: (-(exact[i] - base[i]), -ws[i], i))
    for i in order[:left]:
        base[i] += 1
    return [sign * b * unit for b in base]


def split_even(amount: int, n: int, unit: int = 1, cap: int | None = None) -> list[int]:
    """`split` with n equal weights."""
    if n < 1:
        raise ValueError("n must be at least 1")
    return split(amount, [1] * n, unit, cap)


def describe(amount: int, weights, unit: int = 1, cap: int | None = None) -> str:
    shares = split(amount, weights, unit, cap)
    if isinstance(weights, dict):
        return ", ".join(f"{k}:{s}" for k, s in shares.items())
    return ", ".join(f"{w}:{s}" for w, s in zip(weights, shares))
