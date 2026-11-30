Fix `cronnext.py`, which computes when a scheduled agent job runs next from a five-field cron expression.

Bug report: "`0 12 1 * 1` (noon on the 1st of the month, and noon every Monday) only fired on Mondays that fell on
the 1st."

The module docstring is the contract: every rule in it holds, not only the reported one. Keep the public API.
