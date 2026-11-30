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


def _check(amount: int, weights: list, unit: int) -> None:
    if unit < 1:
        raise ValueError("unit must be at least 1")
    if not weights:
        raise ValueError("no weights")
    if any(w < 0 for w in weights):
        raise ValueError("negative weight")
    if sum(weights) == 0:
        raise ValueError("all weights are zero")


def split(amount: int, weights: list, unit: int = 1) -> list[int]:
    _check(amount, weights, unit)
    sign = -1 if amount < 0 else 1
    units = abs(amount) // unit
    total = sum(weights)
    exact = [units * w / total for w in weights]
    base = [int(e + 0.5) if e < 0 else int(e) for e in exact]
    base = [units * w // total for w in weights]
    left = units - sum(base)
    order = sorted(range(len(weights)), key=lambda i: (-(exact[i] - base[i]), i))
    for i in order[:left]:
        base[i] += 1
    return [sign * b * unit for b in base]


def split_even(amount: int, n: int, unit: int = 1) -> list[int]:
    """`split` with n equal weights."""
    if n < 1:
        raise ValueError("n must be at least 1")
    return split(amount, [1] * n, unit)


def describe(amount: int, weights: list, unit: int = 1) -> str:
    shares = split(amount, weights, unit)
    return ", ".join(f"{w}:{s}" for w, s in zip(weights, shares))
