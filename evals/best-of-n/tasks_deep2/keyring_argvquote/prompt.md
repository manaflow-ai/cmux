## `keyring.py`

Fix unset values in the layered settings resolver, `keyring.py`.

Bug report: "My user settings have `"terminal": {"font": {"family": "Iosevka", "size": 14}}`. A workspace file with
`"terminal": {"font": {"size": null}}` should leave me at 14 (null means the workspace does not set it), but
`get("terminal.font.size")` returns None. A null at the top level, like `"theme": null`, already works."

Contract. In every layer, an object member whose value is null is unset: it is as if the layer did not contain that
key at all, at any depth, wherever the object sits. A key that no layer sets is absent from the resolved settings
(`get` returns its default, `as_dict` does not contain it). An object a layer does set stays, even when every
member is unset: `{"y": {"z": null}}` with nothing below sets `y` to `{}`. An environment variable set to the empty
string is unset in the same way. Items of a keyed list that match by id merge exactly as two objects merge. Everything else
the module docstring and the docstrings of `Settings` describe stays as it is.

## `argvquote.py`

Fix the quoting round trip in `argvquote.py`, which builds the command lines cmux types into terminals and sends
over ssh, and reads saved command lines back.

Bug report: "Re-running a saved task `git commit --allow-empty -m ''` ran `git commit --allow-empty -m` with no
message, and git opened an editor in the agent's terminal. The empty argument just vanished: `join` gave back
`git commit --allow-empty -m ` with a trailing space."

Contract: for every list of strings `argv`, a POSIX `sh` reading `join(argv)` (or `quote(a)` for one string, or the
lines `command_line` and `ssh_argv` build) gets exactly `argv` back, and so does `split(join(argv))`. `quote` returns
its argument unchanged when it is non-empty and made only of the characters in `_SAFE`; otherwise any correct
quoting is fine. `split` reads any command line the way POSIX `sh` word-splits it (blanks, single quotes, double
quotes, backslashes, with no expansion), and raises `ValueError` on an unterminated quote or a trailing backslash.
