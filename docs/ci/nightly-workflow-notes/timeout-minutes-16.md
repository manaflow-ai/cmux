# nightly.yml: timeout-minutes: ${{ 16 }}

At least its steps' own bounds (tests/test_nightly_sign_runner.py): 4 for the pick, 2 for the zero-network
cmux-infra overlay step, 2 for the Intel RC xl pick, and 7 one-minute token and marker steps, 15 in all.

The pick's 4 is the dedicated-builder wait (nightly_build_runner.DEDICATED_WAIT_SECONDS, 1 min) plus the 3
minutes #26048 gave the reads after it. It was 8 while that wait was 5 min; the wait shrank and the 8 stayed,
so the job's steps summed to 19 once the RC steps joined. Over 32 nightly-next runs before this change the
pick step took at most 15 s. It was 14 before the overlay step joined the job.
