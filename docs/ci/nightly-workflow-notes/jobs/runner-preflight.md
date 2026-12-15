# nightly.yml, job `runner-preflight`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-29](../../nightly-workflow-notes.md#note-29)
- `runs-on`: [2026-12-13-runner-preflight-l222.md](../2026-12-13-runner-preflight-l222.md)
- step `Read the preflight without a git fetch`: [2026-11-28-runner-preflight-comments.md](../2026-11-28-runner-preflight-comments.md)
- step `&ci-infra-scripts-local`, `timeout-minutes`: [2026-12-11-rc-no-cancel-zero-network-early-gates.md](../2026-12-11-rc-no-cancel-zero-network-early-gates.md)
- step `&ci-infra-scripts-local`, `run`: [docs/ci/nightly-workflow-notes/2026-12-13-overlay-step-finds-its-script.md](../../nightly-workflow-notes/2026-12-13-overlay-step-finds-its-script.md)
- step `Every routing label has an online runner`, `NIGHTLY_VM_POOL`: [2026-12-04-macos-matrix-pool.md](../2026-12-04-macos-matrix-pool.md)
- step `Nightly tooling-skew (every scripts/ci path and subcommand this commit runs, it has)`: [2026-12-15-tooling-skew-preflight.md](../2026-12-15-tooling-skew-preflight.md)
