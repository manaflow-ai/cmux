Fix `split` in `moneysplit.py`, which divides an invoice amount between payers by weight.

Bug report: "Splitting a refund of -100 cents three ways (weights 1, 1, 1) gave [-34, -34, -34], which adds up to
-102. A positive 100 gives [34, 33, 33] as it should."

The module docstring is the contract: every rule in it holds, not only the reported one. Keep the public API.
