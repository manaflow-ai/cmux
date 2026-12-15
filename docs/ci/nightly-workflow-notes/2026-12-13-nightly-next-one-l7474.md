# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above `- name: Hand the final DMG to the macOS matrix job` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

macos-matrix-nightly checks it while this job goes on (and the verify above runs during the upload).
