## `hunkapply.py`

Fix `apply` in `hunkapply.py`, which applies model-written unified diffs to files that may have drifted since the
model read them.

Bug report: a patch had two hunks. The first added three import lines at the top of the file; the second changed
`return None` to `return 0` in `b()`. The result changed the `return None` in `a()`, a few lines above, instead.

Contract:
- A header `@@ -a,b +c,d @@` says the hunk's old lines (context and `-` lines, `b` of them) start at line `a`
  (1-based) of the original file and its new lines (context and `+`) number `d`. A count left out of the header
  means 1. With `b` = 0 the hunk inserts its lines after line `a` (`a` = 0 inserts at the top).
- Hunks apply in order, each to the result of the ones before it. A hunk is expected at its header position moved
  by everything the earlier hunks did: for each earlier hunk, the lines it added minus the lines it removed, plus the
  drift at which it was found (found position minus the position it was expected at).
- The search tries the expected position, then 1 line before it, 1 after, 2 before, 2 after, and so on up to
  `max_offset`; the first position where the hunk's old lines match exactly wins. A hunk never matches at a position
  that overlaps lines an earlier hunk wrote, or lies before them. No match raises `HunkFailed` with that hunk's
  0-based `index`.
- Keep the public API as it is.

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
