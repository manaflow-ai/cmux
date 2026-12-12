# nightly.yml: ci-infra-pin-missing-takes-stable

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

A pin GitHub says is missing (a hand-set vars.CI_INFRA_PIN naming a cmux-infra commit, never published to
cmux's ci-infra/stable) takes ci-infra/stable, never the in-tree copy: the in-tree scripts/ci lacks the
nightly-steps the workflow calls, and decide died on exit 127 (runs 48611098199, 48612366996, 2026-12-10).
