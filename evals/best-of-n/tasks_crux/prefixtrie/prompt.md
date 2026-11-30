Fix the bookkeeping in `prefixtrie.py`, the counted prefix trie behind our command palette's completion.

Bug report: "After `t.delete_prefix("git")`, `t.count_prefix("g")` still says 4, and `t.complete("g")` still offers
`git` even though `t.get("git")` is gone."

Contract: after any sequence of calls, every count, `len`, `get`, `in` and `complete` agrees with the set of held
keys, and no node is left behind that leads to no key (`node_count()` equals that of a trie built fresh from the
held keys). Every method does what the module docstring and its own docstring say. Keep the public API as it is.
