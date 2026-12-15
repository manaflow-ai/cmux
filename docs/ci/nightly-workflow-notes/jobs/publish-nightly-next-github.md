# nightly.yml, job `publish-nightly-next-github`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-21](../../nightly-workflow-notes.md#note-21)
- `needs`: [2026-11-28-publish-nightly-next-github-comments.md](../2026-11-28-publish-nightly-next-github-comments.md)
- `environment`: [2026-11-28-publish-nightly-next-github-comments.md](../2026-11-28-publish-nightly-next-github-comments.md)
- `runs-on`: [2026-11-26-publish-nightly-next-github.md](../2026-11-26-publish-nightly-next-github.md)
- step *github-token-for-git: [2026-11-27-publish-nightly-next-github-2.md](../2026-11-27-publish-nightly-next-github-2.md)
- step `Checkout publication tooling at the workflow commit`: [pub-tooling-checkout-2.md](../pub-tooling-checkout-2.md)
- step `Download the published feed`, `name`: [nightly-next-github-needs-published-build-output.md](../nightly-next-github-needs-published-build-output.md)
- step `Take the recovered build's source archive`: [docs/ci/nightly-workflow-notes.md#note-46](../../nightly-workflow-notes.md#note-46)
- step `Take the release names lease`: [2026-11-26-publish-nightly-next-github-1.md](../2026-11-26-publish-nightly-next-github-1.md)
