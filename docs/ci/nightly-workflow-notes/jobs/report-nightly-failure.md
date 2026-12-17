# nightly.yml, job `report-nightly-failure`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-fixit-handoff-1.md](../2026-11-26-fixit-handoff-1.md)
- `if`: [2026-11-26-report-nightly-failure-2.md](../2026-11-26-report-nightly-failure-2.md)
- `runs-on`: [2026-11-26-report-nightly-failure-3.md](../2026-11-26-report-nightly-failure-3.md)
- `actions`: [2026-11-28-report-nightly-failure-comments.md](../2026-11-28-report-nightly-failure-comments.md)
- step `Mint the cmux bot App token for the report`: [2026-12-13-report-nightly-failure-l9280.md](../2026-12-13-report-nightly-failure-l9280.md)
- `environment`: [nightly-workflow-notes.md#note-56](../../nightly-workflow-notes.md#note-56)
