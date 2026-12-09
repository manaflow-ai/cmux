# nightly.yml sign-live-code-variant: comments moved out of the workflow

Moved verbatim from `.github/workflows/nightly.yml` to keep it under its size budget (tests/test_ci_workflow_file_size.py).
Each block names the line it stood above. New prose for this job goes here, not in the workflow.

Above `sign-live-code-variant:`:

    # Signs the overlay into the published nightly's app (no bundle code runs while a secret is in reach) on the signer.

Above `Download the live code overlay` (`timeout-minutes: 25`):

    # This job holds the signer the next build is pinned to, so an unbounded step here stalls the feed. 2026-11-30: run
    # 46492724964's download hung 57+ min on a fleet host (normal 3-19 min) while nightly-next-one for 0df778f2 queued behind it,
    # and Leo's NIGHTLY daemon fell 108 min behind main (NOW deploy-lag:leo-daemon). Past 25 min the step fails, the
    # job (continue-on-error) ends, and the signer is free.
