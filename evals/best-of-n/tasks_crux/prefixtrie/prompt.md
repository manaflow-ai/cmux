Fix the bookkeeping in `prefixtrie.py`, the counted prefix trie behind our command palette's completion.

Bug report: "After `t.delete_prefix("git")`, `t.count_prefix("g")` still says 4, and `t.complete("g")` still offers
`git` even though `t.get("git")` is gone."

Every method must do what the module docstring and its own docstring say. Keep the public API as it is.
