# nightly.yml, job `resolve-nightly-cmux-tui-client`: note moved out of the workflow

This note sat above `- *drop-mirror-borrowing-git-store` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

A workspace that borrowed the mirror leaves no alternate behind: the next job on this runner checks out fresh.
