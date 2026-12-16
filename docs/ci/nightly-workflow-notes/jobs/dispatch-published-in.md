# nightly.yml, job `dispatch-published-in`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-49](../../nightly-workflow-notes.md#note-49)
- `environment`: [2026-11-28-dispatch-published-in-comments.md](../2026-11-28-dispatch-published-in-comments.md)
- `needs`: [2026-11-28-dispatch-published-in-comments.md](../2026-11-28-dispatch-published-in-comments.md)
- step `Ask for this build's post-publication run`, `env`: [2026-11-26-dispatch-published-in-1.md](../2026-11-26-dispatch-published-in-1.md)
