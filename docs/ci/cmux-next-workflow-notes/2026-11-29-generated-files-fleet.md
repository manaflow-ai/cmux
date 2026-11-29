# generated-files-fleet: the Mac fallback as a thin waiter

Leo, 2026-11-29 05:44Z (paraphrased): single-label runners must stop holding whole Macs; follow CI v2 (RFD 0030):
"a runner is a slot that routes steps to machines granted by capacity".

The Mac fallback of "cmux-next generated files" (job `generated-files`) held a whole mini as a runner job
(`claim_paused=runner_job`) for 13-24 minutes per run: 1,159 Mac-min in 11-28T13..19:42Z (92 jobs, avg 12.6 min),
3,238 Mac-min over 11-27T23..11-28T19 (311 runs). It needs a Mac (the Swift action and settings export), so it
cannot move to cmux-linux.

`generated-files-fleet` runs on `mac-gateway` (a waiter, no host.lock; its id ends in `-fleet`, so the glaeda hook
admits it) and submits the same work as one `cmux-ci run --class light` step
(`scripts/ci/cmux-next-steps/generated-files-fleet.sh step`), which the capacity ledger places on a mini beside
other work. The step's outputs, summary, regenerated patch and export packs come back as one `--artifact` tarball
and are uploaded under the same names, so the autofix and swift-exports-cache readers see what the Mac job gave.

`generated-files` (the Mac runner job) now runs only when the fleet job did not run the step: fork pull requests,
other repositories, `vars.CI_EVAL_STEP_GATEWAY` unset, `vars.CI_GENERATED_FILES_FLEET=0`, no client on the
gateway, fleet unavailable (69) or a queue timeout (75).
