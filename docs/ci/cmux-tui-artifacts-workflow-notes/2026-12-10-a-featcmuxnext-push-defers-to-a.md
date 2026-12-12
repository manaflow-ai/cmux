cmux-tui-artifacts.yml: 2026-12-10-a-featcmuxnext-push-defers-to-a

Moved from the workflow to keep it under GitHub's file size limit.

A feat-cmux-next push defers to a live push run of any branch that
owns its key, inside its lease, and reuses its tree: that owner
publishes as soon as it builds (cx-y0nf2: no publisher waits for
its macOS daemon tests), and its rerun-deferred-commits job re-runs
this run once the tree is published, which then adopts and tests
it. Until 2026-11-27 it took over from any owner that was not a
feat-cmux-next push (cx-a1q4d, hq-a3 2026-10-14, when a branch
owner published only after those tests): 05-09Z that day lane
keys e611a0cd and 38d1c933 and nightly-next key 96376a3c were
built twice, 284 runner-minutes or 0.64 per merged PR (goal
ci-min-per-pr-140; Leo, 2026-11-21: "whatever we can reuse, we
reuse"). It still takes over from a pull request or dispatch
owner: neither runs rerun-deferred-commits, so a deferral to one
would wait for no hand-off. One feat-cmux-next run builds such a
key: it leaves a cmux-tui-tree-feat-builder-<key> artifact, and a
later feat-cmux-next push of the key defers to that run while it
is active. A lookup that fails keeps the old deferral.

An owner of any kind still active past its lease is stuck (a hung
build): a feat-cmux-next push takes the key over the same way,
and later pushes defer to it, not to the stuck owner, through its
builder marker while it holds its own lease.
