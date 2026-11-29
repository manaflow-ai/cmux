# 2026-11-29-dev-daily-tree-wait

Above job `dev-daily-tree-wait` (cmux NEXT DEV daily tree wait), its `concurrency` block, in `.github/workflows/cmux-next.yml`.

One waiter at a time: the DEV dispatcher starts a run for the tip every 5 minutes, and while feat-cmux-next publishes no tree each waiter held a runner for its whole 55 min (14 overlapping waiters, 780 of the 34,182 base min in 6 h on 2026-11-28 00-02Z, every one failed). The running waiter keeps going; a newer run queues behind it and replaces any older queued one, so the newest tip still gets the next wait (its compile skips on a cancelled wait: tree_state is not ready). The older-tree fallback still lets the newest wait take a tree an earlier tip published.
