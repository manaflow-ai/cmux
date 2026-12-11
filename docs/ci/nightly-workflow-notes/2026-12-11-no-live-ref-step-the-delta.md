# nightly.yml: 2026-12-11-no-live-ref-step-the-delta

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

No live-ref step: the delta job runs on the shared pool with no repository secrets since #78425.
