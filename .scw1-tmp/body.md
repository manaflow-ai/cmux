## Why
Leo: "focus on cicd unfucking for today ... numbero uno" and "if the fix is clear i think you guys should be able to unilaterally push commits directly."

Since ~02:38Z the fast-gates rows "compile (Swift app, build fleet)" and "compile (Swift test targets, build fleet)" went red on many PRs and base with no compile error: `scripts/ci/fleet_compile_result.py` returned `down` (the build controller did not answer) and the step failed with "no fleet verdict (down) ...". Base-red-watch and land-judge counted that as a deterministic compile red.

## What
On a dispatch, a `down` word now fails the job with an `infra:` annotation (`Swift compile (infra)` / `Swift test compile (infra)`: "infra: build fleet down, no compile verdict ... this is not a compile error") and a step-summary line. It still exits 1: no verdict is never a pass. The leo-workspace PR makes land-judge and base-red-watch read that marker as infra.

Test: `python3 -m unittest tests/test_fleet_down_verdict_infra.py`.

This is a patch (marker on the failure), the classification fix is in the leo-workspace PR.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
