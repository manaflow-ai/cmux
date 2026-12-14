# nightly.yml, job `place-nightly-next-hedge`: note moved out of the workflow

This note sat above `POOL_TOKENS: *pool-tokens` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

Polls every 30 s to 2 min for up to 45 min: on the CI pool's hours first, the job token last.
