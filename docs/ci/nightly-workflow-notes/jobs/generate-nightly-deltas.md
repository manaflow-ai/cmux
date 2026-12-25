# nightly.yml, job `generate-nightly-deltas`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `environment`: [2026-11-26-generate-nightly-deltas-1.md](../2026-11-26-generate-nightly-deltas-1.md)
- `runs-on`: [2026-11-26-generate-nightly-deltas-3.md](../2026-11-26-generate-nightly-deltas-3.md)
- `SPARKLE_CHANNEL`: [2026-11-26-generate-nightly-deltas-6.md](../2026-11-26-generate-nightly-deltas-6.md)
- step `Forget the kept clone's sparse-checkout mode`: [2026-11-26-generate-nightly-deltas-2.md](../2026-11-26-generate-nightly-deltas-2.md)
- step `Checkout build ref`: [2026-11-27-generate-nightly-deltas-2.md](../2026-11-27-generate-nightly-deltas-2.md)
- step `Checkout the gh token wrapper at the workflow commit`: [2026-11-26-generate-nightly-deltas-5.md](../2026-11-26-generate-nightly-deltas-5.md)
- step `Download published variant`: [2026-12-14-generate-nightly-deltas-off-signer.md](../2026-12-14-generate-nightly-deltas-off-signer.md)
- step `Download published variant`: [nightly-workflow-notes.md#note-56](../../nightly-workflow-notes.md#note-56)
