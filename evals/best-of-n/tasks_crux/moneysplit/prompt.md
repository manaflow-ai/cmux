Fix `split` in `moneysplit.py`, which divides an invoice amount between payers by weight.

Bug report: "Splitting a refund of -100 cents three ways (weights 1, 1, 1) gave [-34, -34, -34], which adds up to
-102. A positive 100 gives [34, 33, 33] as it should."

Contract (the module docstring says the same; every rule holds, not only the reported one):
- `split(amount, weights, unit=1)` returns a list of ints, one per weight, that sums to exactly `amount`.
- Each share starts as the exact proportional share `amount * w / total` rounded toward zero, and the cents left
  over go one `unit` at a time to the parts with the largest dropped remainder. Ties go to the larger weight, then
  to the earlier part.
- A negative amount splits as its absolute value would, with every share negated.
- A part with weight 0 always gets 0, even when there are cents left over.
- Every share is a multiple of `unit` (5 for currencies that round to 5 cents). An amount that is not a multiple of
  `unit`, a `unit` below 1, a negative weight, or weights that are empty or all 0 raise ValueError.
- Keep the public API as it is.
