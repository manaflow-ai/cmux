A queued run can be superseded before it gets a runner: on 2026-10-14
37% of the queued runs of this workflow were cmux-tui-pin-* merge trees
of pull requests that had moved on, or lane-branch pushes whose branch
had moved, and were cancelled by hand. The workflow group cannot drop
them (a queued run is already admitted, GitHub replaces only a pending
one, and cancel-in-progress would stop uploads), so the run asks here,
before it claims its key, and skips its builds and daemon tests when
superseded (stale=true; scripts/ci/cmux_tui_superseded_push.py has the
rules). main, feat-cmux-next and next-batch/* pushes, pull request runs
and dispatches are never superseded; any lookup failure keeps the run.
