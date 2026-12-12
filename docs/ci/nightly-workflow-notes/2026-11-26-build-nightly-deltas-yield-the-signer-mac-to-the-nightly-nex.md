# nightly.yml: job `build-nightly-deltas`, step "Yield the signer Mac to the nightly-next build loop"

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Before the keyed job asks for the signer Mac; scripts/ci/nightly_deltas_yield.py. Two signers (ultra1, cmux15)
do not wait for the loop (a build may still wait; see the script); one-mini mode or NIGHTLY_NEXT_SIGNERS=1 waits.

2026-12-11: #78425 dropped the step when generate-nightly-deltas left the signer; #79999 put generate-nightly-deltas
back on the signer Mac but not the yield, so a superseded build's deltas held the signer again. The step is back.
One-mini mode is folded (#75070), so the signer count is vars.NIGHTLY_NEXT_SIGNERS, else 2.
