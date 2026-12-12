# nightly.yml: retry-dispatch-release-app

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The retry dispatch must use the release App's separate installation quota. The job's github.token
can be exhausted by the failed build before this control step runs (run 48712495851).
