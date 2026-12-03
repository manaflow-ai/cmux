# cloud-bring-back-no-verdict: a CloudBringBack run in which no case ran

This note covers the `swift-test` job step "CloudBringBack cases gave no verdict", which comes right after "Run CloudBringBack cases in fresh processes". `swift-test-fleet-step.sh` runs the same step on the fleet route.

## When the step fires

The cases need this tree's cmux-tui (`SameTreeDaemonBinary`). `swift-test-cloud-bring-back.sh` fetches the published tree for the commit's cmux-tui inputs, looking once and never waiting. It hands the cases no binary in two situations:

- the tree is not published;
- the fetch failed after placing the binary, so its companions are missing.

Without a binary, the suite's trait skips every case. A run in which no case ran gives no verdict, and it is never a pass. The same holds for:

- a run whose cases did not fit before the job's deadline (`JOB_END_EPOCH`) or the step's own timeout (`CLOUD_BRING_BACK_STEP_SECONDS`);
- a `swift test list` that still fails on SwiftPM's package state after two more tries (the signature `swift-test-with-hang-sampler.sh` retries);
- a case that hung at startup when there was no room for the sampler's retry, with no real red beside it.

In these cases the script writes the reason to `CLOUD_BRING_BACK_NO_VERDICT` (`GITHUB_ENV`) and ends its own step green, and this step fails with:

```
::error title=CloudBringBack no verdict::required tests did not run: ...
```

A real red in a case stays the verdict of the cases' own step, and this step does not run.

## Why the red is in its own step, and why this name

The red needs its own step because of how the readers of a failed step treat it:

- **`tip_swift_suite_plan.js`** (main). It reads a failed step whose name starts with `Run `, `Test `, `Build package and tests` or `Script tests` (`VERDICT_STEP`) as a red on the code, and it never re-runs that tip. A failed step with any other name is no verdict, so the plan retries the tip, up to `MAX_ATTEMPTS` runs in all. By then the tree is usually published. HQ's `tip_suite_plan.js` uses the same pattern.
- **`cmux_next_push_attribution.py`**. `checked_conclusion` proves a job red only through a failed step named like a check (`CHECK_STEP`: test, compile, verify, ...), and it gives up on the whole job when an infrastructure step failed (`INFRA_STEP`: fetch, download, setup, ...). This step's name matches neither, so:
  - alone it proves nothing about the code;
  - beside a real red elsewhere in the job, it leaves that red traced.

  The job still fails, so the range summary still lists it.

Other readers already treat `required tests did not run` as a run that is not whole, never a pass and never a base red:

- `test_reds.py` (`NO_RESULT`), and `base_red_excuse.py` through it.
- `next_batch.py`, for which "cmux-next swift test" is a heavy check: the line reads as truncated, so the job is never a base red and the batch is not green. It gets one rerun, then the batch is bisected.

The fleet suite lanes print the same line for a suite whose cases skipped for the missing cmux-tui (`package-test-lane.sh`, #26870).

## Each case's time

A case starts only when its hang limit and the margin (`JOB_DEADLINE_LEAVE_SECONDS`) fit before the earlier of the job's deadline and the step's timeout:

- The limit is 300 s, except for a test that takes arguments: it runs every argument case in one process, so it keeps 900 s (`CLOUD_BRING_BACK_ARGUMENTS_HANG_SECONDS`).
- `swift-test-with-hang-sampler.sh` runs a startup hang once more with at least 300 s, after about 30 s of sampling the first run. When the limit fits but the limit plus those 330 s does not, the case starts with the retry off (`CMUX_NEXT_TEST_STARTUP_RETRY=0`). A startup hang it then has is no verdict for that case, as the retry would have been, never a red on the code.
- Cases that take arguments run first, while the step has the most room.

## Known gap: the fleet route

On the fleet route, GitHub sees only the job "cmux-next swift test (build fleet)", whose failing step is the unnamed waiter, "Run bash scripts/ci/cmux-next-steps/swift-test-fleet-wait.sh". Attribution reads that step as a check, so a no-verdict red there can be traced to the range. The route was off for every tip run on 2026-12-02: the fleet job was skipped.
