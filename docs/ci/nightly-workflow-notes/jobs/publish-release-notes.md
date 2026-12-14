# nightly.yml, job `publish-release-notes`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [2026-11-26-publish-release-notes-1.md](../2026-11-26-publish-release-notes-1.md)
- `runs-on`: [2026-11-26-publish-release-notes-2.md](../2026-11-26-publish-release-notes-2.md)
- `timeout-minutes`: [2026-11-28-publish-release-notes-comments.md](../2026-11-28-publish-release-notes-comments.md)
- step `Bring the mirror-checkout action from the host's git mirror`, `id`: [mirror-action.md](../mirror-action.md)
- step `Checkout the gh token wrapper at the workflow commit (host git mirror)`: [2026-11-26-publish-release-notes-3.md](../2026-11-26-publish-release-notes-3.md)
