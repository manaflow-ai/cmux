# nightly.yml, job `sign-live-code-variant`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-28-sign-live-code-variant-comments.md](../2026-11-28-sign-live-code-variant-comments.md)
- `runs-on`: [2026-12-03-sign-live-code-variant-runs-on.md](../2026-12-03-sign-live-code-variant-runs-on.md)
- step `Download the grafted variant`: [nightly-workflow-notes.md#note-56](../../nightly-workflow-notes.md#note-56)
