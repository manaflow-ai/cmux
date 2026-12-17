# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above the step "Empty the signed app and daemon asset download directories" in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

A persistent Mac keeps the workspace between jobs: start both download directories empty, so a file an
earlier job left there is never verified or published as this run's.
