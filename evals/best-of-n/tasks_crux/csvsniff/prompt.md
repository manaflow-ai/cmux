Fix `csvsniff.py`, which guesses the dialect of text pasted into cmux so it can be shown as a table. Keep the
public API as it is (`sniff`, `rows`, `split`, `Dialect`, `SniffError`).

Bug report: pasting `name,note\nann,"hi; there"\nbob,"a;b;c"` was split on `;`, not `,`.

The module docstring is the contract; make every part of it hold.
