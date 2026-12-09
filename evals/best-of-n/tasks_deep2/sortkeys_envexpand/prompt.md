## `sortkeys.py`

Fix `sortkeys.py`, the natural ordering used for file trees, tab titles and session lists.

Bug reports:
1. "`img2.png`, `IMG2.png` and `img02.png` come out in a different order every time the folder refreshes."
2. "Opening a build folder whose files carry long timestamp-and-hash names throws a ValueError."
3. "A folder of Arabic-titled chapters sorts strangely next to the numbered ones."
4. "The file tree takes seconds to sort a big `node_modules` listing."

Contract: the module docstring is the spec; follow every rule in it exactly. `natural_key` stays usable as a sort
key on its own. Sorting 50,000 names of about 25 characters must take under 1 s.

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
