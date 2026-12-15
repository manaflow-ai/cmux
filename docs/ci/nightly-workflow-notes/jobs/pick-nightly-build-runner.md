# nightly.yml, job `pick-nightly-build-runner`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-37](../../nightly-workflow-notes.md#note-37)
- `needs`: [2026-11-28-pick-nightly-build-runner-comments.md](../2026-11-28-pick-nightly-build-runner-comments.md)
- `needs`: [2026-11-26-pick-nightly-build-runner-1.md](../2026-11-26-pick-nightly-build-runner-1.md)
- `timeout-minutes`: [timeout-minutes-16.md](../timeout-minutes-16.md)
- `prebuild`: [2026-12-11-nightly-next-prebuild-s-runner-the.md](../2026-12-11-nightly-next-prebuild-s-runner-the.md)
- step `Take a CI pool token over the routing App (snapshot-read-token)`, `POOL_TOKENS`: [2026-11-30-ci-pool-tokens.md](../2026-11-30-ci-pool-tokens.md)
- step `Pick the dedicated builder, else an idle owned Mac, else a moving Blacksmith label`, `UNREAD_OWNED_FALLBACK`: [2026-11-26-pick-nightly-build-runner-2.md](../2026-11-26-pick-nightly-build-runner-2.md)
