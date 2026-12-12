The daemon tests passed for this tree (chief 2026-10-13): one write-once
marker per key, after publish-tree published the tree,
or for a tree another run published unmarked (tree_ready, unmarked). No
publisher writes it (cx-y0nf2): only this job, only after this run's daemon
tests of the same key passed. point-feat-channel moves the feat-cmux-next
channel to a tree whose source.json says daemonTests "separate" only when
the marker exists. Nightly-next promotion no longer reads it (2026-10-28).
Only a macOS run of those tests writes it: a pin push tests on Linux, and
the feat-cmux-next push of its tree then tests it on its Mac pool.
