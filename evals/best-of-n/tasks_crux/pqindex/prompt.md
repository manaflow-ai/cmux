Fix the ordering in `pqindex.py`, the indexed priority queue our job scheduler uses to pick the next job.

Bug report: "I lowered the urgency of a job with `q.update("build", 50)` (it was 1), but `q.pop()` still handed me
`build` before `lint`, which sits at priority 10."

Every method must do what the module docstring and its own docstring say, errors and complexity included. Keep the
public API as it is.
