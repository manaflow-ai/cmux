# cloud-bring-back-no-verdict: a CloudBringBack run in which no case ran

This note covers the `swift-test` job step "Same-tree cmux-tui fetch for the CloudBringBack cases", which comes right after "Run CloudBringBack cases in fresh processes". `swift-test-fleet-step.sh` runs the same step on the fleet route.

## Why the step exists

The cases need this tree's cmux-tui (`SameTreeDaemonBinary`). `swift-test-cloud-bring-back.sh` fetches the published tree for the commit's cmux-tui inputs, looking once and never waiting. When the tree is missing, the suite's trait skips every case. A run in which no case ran gives no verdict, and it is never a pass. The script then writes the reason to `CLOUD_BRING_BACK_NO_VERDICT` (`GITHUB_ENV`) and ends its own step green, and this step fails with:

```
::error title=CloudBringBack no verdict::required tests did not run: ...
```

## Why the red is in its own step

The red needs its own step because of how two readers treat a failed step:

- **`tip_swift_suite_plan.js`** (main). It reads a failed step whose name starts with `Run `, `Test `, `Build package and tests` or `Script tests` (`VERDICT_STEP`) as a red on the code, and it never re-runs that tip. A failed step with any other name is no verdict, so the plan retries the tip, up to `MAX_ATTEMPTS` runs in all. By then the tree is usually published.
- **`cmux_next_push_attribution.py`**. A failed step whose name matches `INFRA_STEP` ("fetch") leaves the exact attribution unresolved. The job still fails, so the range summary still lists it.

Two other readers already treat `required tests did not run` as a run that is not whole, never a pass and never a base red: `test_reds.py` and `base_red_excuse.py` (`NO_RESULT`). The fleet suite lanes print the same line for a suite whose cases skipped for the missing cmux-tui (`package-test-lane.sh`, #26870).
