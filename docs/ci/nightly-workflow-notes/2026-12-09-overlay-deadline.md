# The cmux-infra overlay step runs its network calls under one deadline

Step: "Run cmux-infra's CI scripts at ci-stable" (the `ci-infra-scripts` anchor in `.github/workflows/nightly.yml`).

The step's `timeout-minutes` (3) killed the resolve job of run 48387601083 without saying what hung. That job's second
overlay sat 193 s in a network git call, 6 s after the first overlay had finished in 6 s. Across 220 overlay steps of 12
nightlies, the step took p50 4 s and p99 45 s, so the timeout was not too short; one call stalled.

Now:

- Every network call (`ls-remote`, `fetch`) runs under `bounded`, inside one deadline (`CI_INFRA_OVERLAY_BUDGET_S`,
  default 160 s) that ends before the step's. A stalled call is cut by name, its next try still runs, and the log says
  how long each call took.
- When an earlier overlay of the same job already resolved ci-stable (`CI_INFRA_SHA` in the job's env), the next
  overlay reuses that sha: one sha per job, and no `ls-remote` left to stall.

The same change in cmux-infra's generated form: cmux-infra `cmux/ci_infra_overlay.sh`, detector
`cmux/test_live_ref_steps.py`.

`bounded CAP WHAT CMD...` runs CMD under a perl alarm for at most CAP seconds and never past the step deadline; it logs each call to stderr, and exit 142 means the alarm cut it. stderr passes through, so a caller redirect such as `2> "$work/lsr.err"` still catches git's own error.
