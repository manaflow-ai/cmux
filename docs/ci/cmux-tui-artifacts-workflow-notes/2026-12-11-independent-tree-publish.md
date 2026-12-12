Independent of the daemon tests on every ref (chief 2026-10-13, hq-11;
cx-y0nf2): their macOS runner queues up to ~1 h, and every dev build
waited for the tree. A published tree does not mean the daemon tests
passed: source.json says daemonTests "separate", publish-tree-tested
writes tree/<key>/daemon-tests.json when they do, and the feat-cmux-next
channel (point-feat-channel) requires it; nightly-next promotion does not
(2026-10-28, mark-tree-commits). A run whose tests fail
leaves the tree unmarked; any later testing run of the key finds it so
(tree-preflight daemon_tested, tree-owner-wait unmarked), runs them and
writes the marker. A lane-branch push (tree-preflight's daemon-policy)
does not run them at all.
This job must not need cmux-next-daemon-tests: a job starts only after
every job it needs ends, whatever its `if` says. With that need, no
feat-cmux-next tip of 2026-10-14 published a tree while 12 daemon-test
jobs queued for the one promote runner
(tests/test_cmux_tui_feat_publish_order.py).
