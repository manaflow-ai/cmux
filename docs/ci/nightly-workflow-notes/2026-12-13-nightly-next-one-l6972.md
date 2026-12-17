# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above `NIGHTLY_COMPILE_ARCHS: arm64` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

This lane and its prebuild/hedge only produce the arm64 DMG. Intel publishes separately.
