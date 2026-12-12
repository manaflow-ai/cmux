# daemon-test-fleet: the daemon tests job as a fleet Mac step

Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 / RFD 0030
(a runner is a slot that routes steps to machines granted by capacity).

`daemon-test-fleet` runs on the gateway runner (`vars.CI_EVAL_STEP_GATEWAY`, else cmux-linux), fetches the
controller's client (.github/actions/fleet-client) and sends `scripts/ci/cmux-next-steps/daemon-test-fleet-step.sh`
at the head commit (the same-tree head for a same-tree dispatch) as one `--class isolated` step, so the controller's
capacity ledger picks the Mac and no runner holds one for the job. The step runs the job's own steps in the job's
order: web bundles, `swift build --build-tests`, string catalogs, the FFI lockfile clean, the same-tree cmux-tui
fetch (the job's tree key and publisher sha), the daemon capability check, the live-daemon suites and the
state-resource regressions, with the job's limits. `scripts/ci/cmux-next-steps/daemon-test-fleet-wait.sh` waits on it.

It takes a run only when the Mac job would run and all hold: this repository's owner, `vars.CMUX_FLEET_CONTROLLER`
set, `vars.CI_CMUX_NEXT_DAEMON_TEST_STEP != '0'`, not a pull request, and not the generated-files fold host (the
fold's verdict is the Mac job's `generated_files` output). Its verdict is `pass`, `fail` or `unavailable`.

`cmux-next daemon tests` (the Mac job) skips on `pass` or `fail`; on `unavailable` (no client, no route from the pool
to the controller, queue timeout, the step never finished) or when the fleet job is skipped, it runs on its Mac
runner as before. Forks, pull requests and `CI_CMUX_NEXT_DAEMON_TEST_STEP=0` keep the in-runner path.

The jobs that read the daemon tests' result read both: swift-exports-cache takes a fleet `pass` as the job's success,
and same-tree-status-daemon and push-attribution have the fleet job in their needs.

The fleet step skips the same-inputs reuse lookup, the base exports pack (fold host only) and the artifact uploads.
