## `envexpand.py`

Fix strict mode in `envexpand.py`, the variable expansion behind workspace configs and `.env` files.

Bug report: "We turned on strict expansion so a missing secret fails the launch instead of starting the agent with
an empty token. `expand('$API_TOKEN', env, strict=True)` raises as it should, but our config says
`--token=${API_TOKEN}` and that one quietly expands to `--token=` and the agent starts with no token."

Contract: with `strict=True`, an expansion raises `UnsetVariable` (with the variable's `name`) whenever the result
would need the value of a variable that is not set, whatever form references it, and wherever the text came from:
every function that takes `strict` applies it to all the text it expands (except what is documented as literal).
`${NAME:-word}` and `${NAME-word}` need NAME's value only when they do not use `word`, and need what `word`
references only when they do use it: a default that is not used is never evaluated. Without `strict` nothing
raises `UnsetVariable` and every result stays exactly as it is today.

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
