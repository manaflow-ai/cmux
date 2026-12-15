# nightly.yml, job `build-nightly-app`: note moved out of the workflow

This note sat above `- &one-restore-bun-webview` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

A reused app skips the shared web-bundle path, but the one-job webview check still needs Bun.
