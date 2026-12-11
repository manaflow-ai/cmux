# nightly.yml: 2026-12-11-the-overlay-runs-once-after-the

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The overlay runs once, after the warm checkout (tests/test_nightly_overlay_after_warm_checkout.py); it reads no secret.
