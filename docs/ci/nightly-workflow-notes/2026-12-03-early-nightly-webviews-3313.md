# nightly.yml: job `early-nightly-webviews`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The one-job loop's only type check: without this a red reached no fixer (2026-11-25 01:59-04:26Z, four
nightlies; fixit-handoff.yml had never run). The checks step may continue on error, so !cancelled(), not failure().
