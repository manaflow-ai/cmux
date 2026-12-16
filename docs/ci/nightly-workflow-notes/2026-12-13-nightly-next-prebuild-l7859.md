# nightly.yml, job `nightly-next-prebuild`: note moved out of the workflow

This note sat above `NIGHTLY_NEXT_PREBUILD: *off-signer-prebuild` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

Producer and hedge jobs do not call prebuild-take.sh's take path, so they have no producer needs to read.
