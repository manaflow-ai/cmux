# swift-test-fleet: the swift test job as a fleet Mac step

Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 / RFD 0030
(a runner is a slot that routes steps to machines granted by capacity).

`swift-test-fleet` runs on the gateway runner (`vars.CI_EVAL_STEP_GATEWAY`, which takes no host lock for a -fleet job; else cmux-linux), fetches the controller's client (.github/actions/fleet-client) and sends
`scripts/ci/cmux-next-steps/swift-test-fleet-step.sh` at the head commit as one `--class isolated` step, so the
controller's capacity ledger picks the Mac and no runner holds one for the job's 20 to 40 minutes. The step runs
the job's own steps in the job's order (`scripts/ci/cmux-next-steps/swift-test-fleet-wait.sh` waits on it).

It takes a run only when all hold: this repository's owner, `vars.CMUX_FLEET_CONTROLLER` set,
`vars.CI_CMUX_NEXT_SWIFT_TEST_STEP != '0'`, not a pull request, and not the generated-files fold host
(the fold's verdict output is the Mac job's). Its verdict is `pass`, `fail` or `unavailable`.

`cmux-next swift test` (the Mac job) skips on `pass` or `fail`; on `unavailable` (no client, no route from the
pool to the controller, queue timeout, the step never finished) or when the fleet job is skipped, it runs on its
Mac runner as before. Forks, pull requests and `CI_CMUX_NEXT_SWIFT_TEST_STEP=0` keep the in-runner path.
push-attribution reads both jobs.
