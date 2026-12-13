# cmux-tui-artifacts.yml: 2026-12-09-coalesce-hold-window

Moved from the workflow to keep it under GitHub's file size limit.

One build per HOLD-minute window on the feat-cmux-next tip (base-coalesce.yml), not one per merge.
2026-11-21 05-11Z: feat-cmux-next pushes built about 9 new tree keys an hour, each key's three
targets plus its daemon tests, about 1,700 runner-minutes an hour (cmuxterm-hq
docs/ci/ci-cut-ledger.md). The first push of each window runs this workflow as before; every other
push stops here (tree-preflight and everything after it skip, no runner taken). Only that first
push builds a tree: commits after it resolve through the readers' fallback to the newest published
tree, or through cmux-tui-tree-request.yml re-running the commit's own run on demand (a re-run,
attempt > 1, always runs).
nightly-next pushes, main, dispatches and every other ref never coalesce (the coalesce job is
skipped on them). Bisect on a red: base-red-watch's commit_bisect over the window's range.
vars.NEXT_TUI_ARTIFACTS_COALESCE = '0' builds every push again; vars.NEXT_TUI_ARTIFACTS_HOLD_MINUTES
sets the window (default 60: about 48 pushes fit the marker search's 40 commits
and the probe fallback's 50 only up to an hour; about 24 builds a day).
BUILD_QUEUE_DEPTH_ONE (2026-12-01): the window is now a queue of depth one (base-coalesce.yml until_done). One
build is in flight; every push that lands meanwhile builds nothing; the first push after it ends (coalesce-ended
below, whatever the result) builds the tip. HOLD is only how long a run that died without its end marker holds the
queue. With the wall-clock window the first push of each hour built and every later one waited for the next hour
whether or not anything was building: a 10:09Z merge (da98c7f0663a) was in no tryable build at 10:58Z and neither
were the next four, the channel was 100 commits behind, and the 08:00Z and 09:00Z builds overlapped on the same
builders (123 and 91 min a run against 66-72 alone). Leo, 2026-12-01: "if the nightlies are slow or builds are
slow that's a problem we should be able to incrementally keep going and have all the stuff be acached".
Worst case from merge to a build that starts on it or a later tip: what is left of the build in flight (at most
HOLD) plus the gap to the next push. vars.NEXT_TUI_ARTIFACTS_UNTIL_DONE = '0' restores the wall-clock window.
