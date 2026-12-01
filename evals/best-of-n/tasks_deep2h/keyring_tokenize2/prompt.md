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

## `tokenize2.py`

Fix `tokenize2.py`, the escape-sequence tokenizer that sits between the PTY reader and the terminal screen.

Bug reports:
1. "Pasting a big image with an inline-image escape (or copying a large buffer over OSC 52) freezes the pane for
   tens of seconds. The PTY delivers it in 4 KB reads."
2. "Hyperlinks (OSC 8) sometimes swallow the text after them when output is slow, but `cat` of the same file is
   fine."

Contract: the rules in the module docstring stand as written. For any way of cutting a byte stream into chunks,
the tokens from all `feed` calls followed by `flush()`, with adjacent text tokens joined and empty text tokens
dropped, equal what `tokenize` returns for the whole stream at once. `feed` still returns text as soon as it has
it. The total cost of feeding a stream is linear in its length however it is chunked: an 8 MB OSC fed in 4 KB
chunks must tokenize in well under 1 s.
