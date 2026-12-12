# nightly.yml: 2026-12-11-no-live-ref-step-the-matrix

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

No live-ref step: the matrix legs never ran the cmux-infra overlay; adding a token-based overlay is its own change.
