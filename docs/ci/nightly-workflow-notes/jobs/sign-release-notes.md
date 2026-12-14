# nightly.yml, job `sign-release-notes`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-12](../../nightly-workflow-notes.md#note-12)
- `runs-on`: [docs/ci/nightly-workflow-notes.md#note-50](../../nightly-workflow-notes.md#note-50)
- `pull-requests`: [2026-11-28-sign-release-notes-comments.md](../2026-11-28-sign-release-notes-comments.md)
- `PUBLISHED_SHA`: [2026-11-26-sign-release-notes-2.md](../2026-11-26-sign-release-notes-2.md)
- step `Checkout the build commit (host git mirror)`: [checkout-the-build-commit-host-git-mirror.md](../checkout-the-build-commit-host-git-mirror.md)
- step *wait-through-github-api-rate-l: [2026-11-26-sign-release-notes-1.md](../2026-11-26-sign-release-notes-1.md)
- step `Fetch the commits since the newest published notes`, `env`: [2026-11-26-sign-release-notes-fetch-the-commits-since-the-newest-publis.md](../2026-11-26-sign-release-notes-fetch-the-commits-since-the-newest-publis.md)
- step `Mint the private-names read token`: [2026-12-11-the-private-names-steps-of-publish.md](../2026-12-11-the-private-names-steps-of-publish.md)
