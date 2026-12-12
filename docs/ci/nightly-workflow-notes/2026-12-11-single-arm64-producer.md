# nightly.yml: single-arm64-producer

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

nightly-next-one and its prebuild/hedge copies are the single arm64 producer. The decide output is the
multi-variant JSON used by the split matrix and is rejected by one-job.sh.
