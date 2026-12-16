# nightly.yml, job `retry-nightly-next`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-24](../../nightly-workflow-notes.md#note-24)
- `runs-on`: [2026-12-12-retry-nightly-next.md](../2026-12-12-retry-nightly-next.md)
- `timeout-minutes`: [2026-11-28-retry-nightly-next-comments.md](../2026-11-28-retry-nightly-next-comments.md)
- step `Read scripts/ci from the host's git mirror`: [2026-11-27-retry-nightly-next-1.md](../2026-11-27-retry-nightly-next-1.md)
- step `Mint the release App token for retry dispatches`: [2026-12-11-retry-dispatch-release-app.md](../2026-12-11-retry-dispatch-release-app.md)
