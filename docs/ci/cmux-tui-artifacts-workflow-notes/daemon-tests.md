# `cmux-tui-artifacts.yml` daemon-tests job

Notes moved out of `.github/workflows/cmux-tui-artifacts.yml` to keep the workflow file under the size guard (`tests/test_ci_workflow_file_size.py`).

## `cmux_next_ daemon tests` (marker, route)

A pass here writes tree/<key>/daemon-tests.json (publish-tree-tested),
which the feat-cmux-next channel (point-feat-channel) requires. Since
2026-10-28 nightly-next promotion does not wait for it: mark-tree-commits
marks a published tree whatever these tests say (Leo, 2026-10-23: "we
want no smoke tests"). Leo, 2026-10-26: "I THOUGHT THESE
COULD JUST GO ON LINUX". None of the cmux_next_ tests is gated to macOS
and cmux-tui.yml's Linux job runs the whole workspace, so every attempt
of every event takes owned Linux: no owned-Mac queue
(side-std held these jobs 20+ min on 2026-10-26) and no share of the
promote mini the Release compile needs. The tests that need macOS
(Keychain, Seatbelt, wakeup counters) run in their own workflow,
cmux-next-daemon-macos-shadow.yml, which gates nothing and keeps a Mac
wait out of this run (tests/test_cmux_tui_daemon_tests_gate.py). One job, not a matrix:
the compile of the test binaries is most of the wall time, and shards
would each repeat it. cmux_tui_publisher_testing.py finds this job by
its name's "cmux_next_ daemon tests" prefix, so older runs' names with
a runner suffix still count. Leo, 2026-10-27: "ok do NOT label stuff as
os=linux...": the name, steps and marker name no runner OS.
The nightly path (dispatch, nightly-next, feat-cmux-next) takes the nightly's one-job on-demand JIT label on
every attempt: a whole VM, not a cmux-linux pool slot. The acpmux lib test rustc alone outgrows a slot's 14 GiB
memory.max: job 141082665250 (run 46178446718, 2d0f28f5, 2026-11-28) was SIGKILLed at CARGO_BUILD_JOBS=3, 2
and 1 (one rustc at a time) over 49 min, as were jobs 140997699588 and 141050286394's builds that day, so no
tree after 1708b0ea got its marker and nightly-next stayed there. The retry route waited on a rerun that never
came (none of those runs had an attempt 2). Not cmux-need-xl: spot pool VMs serve it too
(linux_retry_runner above), and a pool slot is the 14 GiB that failed. A rerun leaves the pool that failed it
(run 46107444639, cargo registry EACCES on one cmux-linux box) the same way.
The overflow switch (vars.CI_OVERFLOW_LINUX, scripts/ci/one_linux_label.py) moves pr-pipeline.yml's linux job too,
so the feat-cmux-next push that saves the test target (scripts/ci/cmux-tui-test-target.sh) builds where the pull
requests restore it: its key holds the workspace path, /home/runner/work on the pool, /home/runner/_work on
Blacksmith. 2026-11-28 08:30-11:40Z: every overflow PR missed (a cold 20 min), and every push's job on the pool
was cut by a runner shutdown 18-23 min in (cmuxterm-hq#36618) before its save, so pool PRs kept restoring the
04:00Z save with 686-887 files changed and compiled 28-40 min.
