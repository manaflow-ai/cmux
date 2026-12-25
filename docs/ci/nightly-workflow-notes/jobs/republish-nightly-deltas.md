# nightly.yml, job `republish-nightly-deltas`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [docs/ci/nightly-workflow-notes.md#note-5](../../nightly-workflow-notes.md#note-5)
- `continue-on-error`: [2026-11-26-republish-nightly-deltas-2.md](../2026-11-26-republish-nightly-deltas-2.md)
- `runs-on`: [docs/ci/nightly-workflow-notes.md#note-47](../../nightly-workflow-notes.md#note-47) and 2026-11-30-republish-nightly-deltas-off-signer.md
- `timeout-minutes`: [2026-11-26-republish-nightly-deltas-1.md](../2026-11-26-republish-nightly-deltas-1.md)
- step `Wait through GitHub API rate limits in this job's gh calls`, `run`: [2026-11-26-republish-nightly-deltas-2.md](../2026-11-26-republish-nightly-deltas-2.md)
- step `Mint the release App token that reads the Dev ring switch`: [2026-11-26-republish-nightly-deltas-mint-the-release-app-token-that-rea.md](../2026-11-26-republish-nightly-deltas-mint-the-release-app-token-that-rea.md)
