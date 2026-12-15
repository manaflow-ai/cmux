# nightly.yml, job `build-nightly-deltas`: note moved out of the workflow

This note sat above `- name: Select the SDK of the selected Xcode` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

Not *select-xcode-sdk: that one carries the signing job's `!env.LEFT_SLOT`; here it runs with its Xcode
selection, always (tests/test_nightly_job_sdkroot.py).
