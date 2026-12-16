# nightly.yml, job `pack-nightly-dmg-kit`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- job: [2026-12-14-bsn-create-dmg-off-signer.md](../2026-12-14-bsn-create-dmg-off-signer.md)
- `runs-on`: [2026-12-14-bsn-create-dmg-off-signer.md](../2026-12-14-bsn-create-dmg-off-signer.md)
- step &restore-pinned-node-22 (`Restore pinned Node 22 from the CI cache bucket`): [docs/ci/nightly-workflow-notes.md#note-55](../../nightly-workflow-notes.md#note-55)
- step *set-up-node: [docs/ci/nightly-workflow-notes.md#note-7](../../nightly-workflow-notes.md#note-7)
- step `Upload create-dmg`, `retention-days`: [2026-12-14-bsn-create-dmg-off-signer.md](../2026-12-14-bsn-create-dmg-off-signer.md)
