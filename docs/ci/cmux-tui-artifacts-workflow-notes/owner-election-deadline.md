# tree-preflight: the owner election deadline

The election ends at a deadline: the run list, each fetch and
each key read get what is left of it, and timeout's --kill-after
ends a call that ignores SIGTERM. 2026-10-28: the authority
answered HTTP 000 and this loop fetched one run's commit after
another until the job timeout killed it (run 40650195591, commit
a09b77c1). GitHub calls that cancelled and nothing re-runs it, so
the commit never built its tree and nightly-next could not
promote it. At the deadline the election keeps the lowest owner
it found, and with none this run owns the key and builds: a
duplicate build is acceptable, a lost one is not. SECONDS counts
whole seconds, so a call may end up to 3 s past the deadline.
It ends 200 s into this step (bash SECONDS), whatever the tree
checks and the claim before it took; the rest of the 6 minute job
timeout covers the steps before this one and the same-SHA lookup
after it. ELECTION_DEADLINE_SECONDS overrides it in tests.
