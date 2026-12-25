# nightly.yml, job `build-nightly-deltas`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-sentry-dsyms-nightly-1.md](../2026-11-26-sentry-dsyms-nightly-1.md)
- `NIGHTLY_DELTAS_NEAREST_SHIPPED`: [2026-11-28-build-nightly-deltas-comments.md](../2026-11-28-build-nightly-deltas-comments.md)
- step *github-token-for-git: [2026-12-11-no-live-ref-step-the-delta.md](../2026-12-11-no-live-ref-step-the-delta.md)
- step *github-token-for-git: [2026-11-27-build-nightly-deltas-1.md](../2026-11-27-build-nightly-deltas-1.md)
- step `Select Xcode`: [2026-11-26-build-nightly-deltas-select-xcode.md](../2026-11-26-build-nightly-deltas-select-xcode.md)
- step `Select the SDK of the selected Xcode`: [2026-12-13-build-nightly-deltas-l6327.md](../2026-12-13-build-nightly-deltas-l6327.md)
- step `Download published variant (parallel)`: [docs/ci/nightly-workflow-notes.md#note-8](../../nightly-workflow-notes.md#note-8)
- step `Download published variant`, `path`: [2026-11-26-build-nightly-deltas-download-published-variant.md](../2026-11-26-build-nightly-deltas-download-published-variant.md)
- step `Yield the signer Mac to the nightly-next build loop`: [2026-11-26-build-nightly-deltas-yield-the-signer-mac-to-the-nightly-nex.md](../2026-11-26-build-nightly-deltas-yield-the-signer-mac-to-the-nightly-nex.md)
