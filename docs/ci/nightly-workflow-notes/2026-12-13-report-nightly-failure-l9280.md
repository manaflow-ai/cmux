# nightly.yml, job `report-nightly-failure`: note moved out of the workflow

This note sat above `- name: Mint the cmux bot App token for the report` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

The job token's hour was spent and this report waited 30 min on a 403 (run 48722212934); the App has its own.
