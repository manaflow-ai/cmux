# nightly.yml: signer-digest

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The signer split: the take admits nightly-next-build's archive only when its sha256 is that job's output and its
hand-off manifest meets the build-anywhere rule. Why: docs/ci/nightly-workflow-notes/2026-12-09-nightly-next-signer-split.md
