"""Split an amount of money (in integer minor units, e.g. cents) between parts by weight.

split(amount, weights, unit=1) -> list[int], one share per weight, summing to exactly `amount`.

Each share starts as the exact proportional share amount * w / total, rounded toward zero to a multiple of `unit`.
What is left over is handed out one `unit` at a time to the parts with the largest dropped remainder; ties go to
the larger weight, then to the earlier part. A negative amount splits as its absolute value would, every share
negated. A part with weight 0 always gets 0. Every share is a multiple of `unit`.

`weights` may also be a dict of name -> weight: the result is then a dict with the same keys in the same
order ("earlier" means earlier in that order). split_even and describe take what split takes.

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


def split(amount: int, weights, unit: int = 1):
    if isinstance(weights, dict):
        return dict(zip(weights, split(amount, list(weights.values()), unit)))
    _check(amount, weights, unit)
    sign = -1 if amount < 0 else 1
    units = abs(amount) // unit
    total = sum(Fraction(w) for w in weights)
    exact = [Fraction(units) * Fraction(w) / total for w in weights]
    base = [int(e) for e in exact]  # toward zero; e >= 0 here
    left = units - sum(base)
    order = sorted((i for i, w in enumerate(weights) if w > 0),
                   key=lambda i: (-(exact[i] - base[i]), -Fraction(weights[i]), i))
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
    if isinstance(weights, dict):
        return ", ".join(f"{k}:{s}" for k, s in shares.items())
    return ", ".join(f"{w}:{s}" for w, s in zip(weights, shares))
