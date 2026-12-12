# dev-release-fleet: the DEV daily Release compile as a fleet Mac step

Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 / RFD 0030
(a runner is a slot that routes steps to machines granted by capacity).

On a dev_daily dispatch, `cmux-scheme-compile` ("cmux NEXT DEV Release compile") held a Mac runner for a whole
Release compile, about 15 minutes a run. `dev-release-fleet` runs on the gateway runner
(`vars.CI_EVAL_STEP_GATEWAY`, else cmux-linux), fetches the controller's client (.github/actions/fleet-client) and
sends `scripts/ci/cmux-next-steps/dev-release-fleet-step.sh` at `inputs.dev_daily_sha` as one `--class isolated`
step, so the controller's capacity ledger picks the Mac. The step runs the job's own compile steps in the job's
order: select Xcode, the same-tree cmux-tui fetch (the job's tree key and publisher sha), Rust, the in-tree acpmux,
the web bundles, then `scripts/cmux-next/compile-dev-release.sh` with the job's Release settings.
`scripts/ci/cmux-next-steps/dev-release-fleet-wait.sh` waits, fetches the zip (`--artifact`, then
`client artifact STEP`) and the job uploads it under the Mac job's name, `cmux-next-dev-daily-unsigned-<sha>`, with
the same retention and compression, so cmux-next-dev-daily.yml and dev_release_product_reuse.py read it unchanged.

It takes a run only when the Mac job's compile step would run on a dev_daily dispatch and all hold: this
repository's owner, `vars.CMUX_FLEET_CONTROLLER` set, `vars.CI_DEV_RELEASE_FLEET != '0'`, and no REF capture
(`vars.CMUX_NEXT_HYBRID_REF_CAPTURE`, `inputs.hybrid_ref_capture`), which needs the Mac job's frontend command lines.

Verdicts: `pass` (the zip reached the runner and was uploaded), `fail` (a step failed), `unavailable` (no client, no
route, queue timeout, the step never finished, or a pass whose zip could not be fetched). On `pass` or `fail` the
Mac job is skipped; on `unavailable`, or when the fleet job is skipped, it runs on its Mac runner as before.
`request-cmux-next-dev-publish` takes a fleet `pass` as the compile's success.

The fleet path skips the same-inputs reuse lookup and its record (they need the Mac's xcodebuild and a token), the
Blacksmith compile cache and the host cache record; it compiles with the compilation cache off, as the Mac job does
on any runner that is not a glaeda host. Fallback: `vars.CI_DEV_RELEASE_FLEET = '0'`.
