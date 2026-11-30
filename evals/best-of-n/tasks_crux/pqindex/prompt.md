Fix the ordering in `pqindex.py`, the indexed priority queue our job scheduler uses to pick the next job.

Bug report: "I lowered the urgency of a job with `q.update("build", 50)` (it was 1), but `q.pop()` still handed me
`build` before `lint`, which sits at priority 10."

Contract: at every moment, the queue pops in order of (priority, tie stamp), smallest first, whichever methods
built it, and every method gives out tie stamps exactly as the module docstring says. Every method does what its
docstring says, errors included, and `pop`, `push`, `update` and `remove` stay O(log n) (200,000 mixed operations
on 20,000 keys in under two seconds). Keep the public API as it is.
