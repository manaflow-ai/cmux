Fix `linediff.py`, which renders the unified diffs on cmux's file-change cards.

Bug report: two changes separated by exactly 6 unchanged lines (with the default context of 3) came out as two
hunks; they should be one hunk, as GNU diff prints. The `ignore_space` option is also not honoured.

The module and function docstrings are the contract, exactly; keep the public API as it is.
