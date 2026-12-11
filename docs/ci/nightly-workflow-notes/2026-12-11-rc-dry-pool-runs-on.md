# nightly.yml: rc-dry-pool-runs-on

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

RC_DRY_POOL: an rc-dry/** run (decide's RC track that signs, notarizes and publishes nothing) builds on the general
Mac pool (mac-std): the nightly-only runners admit protected refs only (main, nightly-next,
rc/*), and anyone with write can push rc-dry/**. Every runs-on that can name a nightly-only label leads with
this clause (tests/test_nightly_rc_dry_publishes_nothing.py: rc-dry never routes to the nightly-only pool).
