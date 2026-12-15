# nightly.yml, job `macos-matrix-vm`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-12-03-macos-matrix-nightly.md](../2026-12-03-macos-matrix-nightly.md)
- the job: [2026-12-04-macos-matrix-pool.md](../2026-12-04-macos-matrix-pool.md)
- `runs-on`: [2026-12-10-the-leg-s-pool-label-routed-by-runner-pr-l4933.md](../2026-12-10-the-leg-s-pool-label-routed-by-runner-pr-l4933.md)
- `timeout-minutes`: [2026-12-10-macos-matrix-leg-phase-bounds.md](../2026-12-10-macos-matrix-leg-phase-bounds.md)
- step *github-token-for-git: [2026-12-11-no-live-ref-step-the-matrix.md](../2026-12-11-no-live-ref-step-the-matrix.md)
- step `Check this macOS on this host`, `NIGHTLY_MATRIX_DMG_WAIT_MINUTES`: [nightly-matrix-dmg-wait-minutes-10.md](../nightly-matrix-dmg-wait-minutes-10.md)
- step `Report where the leg stood`: [2026-12-10-a-step-cut-by-its-timeout-may-never-run-l4984.md](../2026-12-10-a-step-cut-by-its-timeout-may-never-run-l4984.md)
