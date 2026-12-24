# nightly.yml, job `prepare-live-code-variant`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-12-13-live-code-variant-signer-split.md](../2026-12-13-live-code-variant-signer-split.md)
- step `Download the live code overlay (parallel ranges)`: [2026-12-01-live-code-overlay-parallel-download.md](../2026-12-01-live-code-overlay-parallel-download.md)
