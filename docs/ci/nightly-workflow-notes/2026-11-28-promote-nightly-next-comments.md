# nightly.yml promote-nightly-next: comments moved out of the workflow

Moved verbatim from `.github/workflows/nightly.yml` to keep it under its size budget (tests/test_ci_workflow_file_size.py).
Each block names the line it stood above. New prose for this job goes here, not in the workflow.

Above `environment: nightly-next-promote`:

    # Holds only the release App credentials (CMUX_RELEASE_APP_*).

Above `- &hold-the-whole-mac`:

    # First, before any checkout or secret: the whole mini (glaeda's exclusive class), as the signing jobs.

Above `- &claim-root-checkout-mac`:

    # Before the release App secret: the claim again, and a keychain a killed job left is removed.

Dispatch a promote with `--ref main` (`gh workflow run nightly.yml --ref main -f promote_nightly_next_sha=SHA`): this job runs only when `github.ref` is `refs/heads/main`, so a dispatch on feat-cmux-next skips every job.
