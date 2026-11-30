Fix `prefixtrie.py`, the counted prefix trie behind our command palette's completion.

Bug report: "After `t.delete_prefix("git")`, `t.count_prefix("g")` still says 4, and `t.complete("g")` still offers
`git` even though `t.get("git")` is gone."

Contract (the module docstring says the same):
- Keys are strings; the empty string is a valid key. `len(t)` is the number of keys held.
- `count_prefix(p)` is the number of held keys that start with `p` (every key starts with `""`), answered without
  walking the subtree: it must stay O(len(p)).
- `delete(key)` removes exactly that key and returns whether it was held. `delete_prefix(p)` removes every key that
  starts with `p` (including `p` itself) and returns how many it removed. Neither touches any other key.
- After any deletes, no node is left behind that leads to no key: `t.node_count()` equals what a trie built fresh
  from the remaining keys would report.
- `complete(p, limit)` returns up to `limit` held keys that start with `p`, highest weight first, then
  alphabetically on equal weight. `insert(key, weight)` of a key already held replaces its weight (it does not add
  to it) and does not change `len` or any count.
- Keep the public API as it is.
