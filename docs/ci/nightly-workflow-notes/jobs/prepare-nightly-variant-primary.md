# nightly.yml, job `prepare-nightly-variant-primary`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [2026-11-26-prepare-nightly-variant-primary-1.md](../2026-11-26-prepare-nightly-variant-primary-1.md)
- `if`: [2026-11-28-prepare-nightly-variant-primary-comments.md](../2026-11-28-prepare-nightly-variant-primary-comments.md)
- step `&checkout-build-ref-2`, `submodules`: [2026-11-26-prepare-nightly-variant-primary-reuse-a-successful-primary-p-3.md](../2026-11-26-prepare-nightly-variant-primary-reuse-a-successful-primary-p-3.md)
- step `Add the workflow commit's new step scripts to an older build tree`: [2026-11-26-prepare-nightly-variant-primary-reuse-a-successful-primary-p-5.md](../2026-11-26-prepare-nightly-variant-primary-reuse-a-successful-primary-p-5.md)
- step `Download the Ghostty dependency license trees (cmux-next)`: [2026-11-26-prepare-nightly-variant-primary-reuse-a-successful-primary-p-4.md](../2026-11-26-prepare-nightly-variant-primary-reuse-a-successful-primary-p-4.md)
- step `Prove the browser-data import is compiled out (cx-f58x notary test)`: [docs/ci/nightly-workflow-notes.md#note-40](../../nightly-workflow-notes.md#note-40)
- step `&thin-bundle-to-the-variant-arch`, `if`: [2026-11-26-prepare-nightly-variant-primary-2.md](../2026-11-26-prepare-nightly-variant-primary-2.md)
- step `Upload prepared app for signing`: [2026-11-26-prepare-nightly-variant-primary-3.md](../2026-11-26-prepare-nightly-variant-primary-3.md)
