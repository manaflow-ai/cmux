# nightly.yml: rc-engine-slices

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

An RC ships Intel and Apple silicon builds; each needs its Chromium engine slice (the fetch and the thin
bundle only warn). scripts/cmux-next/require-cef-archs.sh; release.yml runs the same check.
