Fix `pqindex.py`, the indexed priority queue our job scheduler uses to pick the next job.

Bug report: "I lowered the urgency of a job with `q.update("build", 50)` (it was 1), but `q.pop()` still handed me
`build` before `lint`, which sits at priority 10."

Contract (the module docstring says the same):
- A smaller priority pops first. Among equal priorities, the item whose *tie stamp* is oldest pops first. An item
  gets a fresh tie stamp when it is pushed, and when `update` gives it a priority different from its current one;
  `update` to the priority it already has changes nothing at all (it keeps its stamp and its place).
- `update(key, priority)` works whether the new priority is smaller or larger than the old one.
- `remove(key)` removes any item, wherever it sits in the heap, and returns its priority; the order of everything
  else is unaffected.
- `pushpop(key, priority)` is `push` followed by `pop` as one step: it returns exactly what that pair would, and
  leaves the queue exactly as that pair would (including which key pops on a tie).
- `merge(other)` moves every item of `other` into this queue with its priority and empties `other`. Merged items
  get fresh tie stamps after every item already queued here, and keep their pop order from `other` among
  themselves. If any key of `other` is already queued here, it raises `ValueError` and changes neither queue.
- `push` (and `pushpop`) of a key that is already queued raises `ValueError`; `update`, `remove` and `priority` of a key that is not
  queued raise `KeyError`; `pop` and `peek` on an empty queue raise `IndexError`.
- `pop`, `push`, `update` and `remove` stay O(log n): 200,000 mixed operations on a queue of 20,000 keys must finish
  in under two seconds.
- Keep the public API as it is.
