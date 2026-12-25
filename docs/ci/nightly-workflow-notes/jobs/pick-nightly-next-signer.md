# nightly.yml, job `pick-nightly-next-signer`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [pick-nightly-next-signer.md](../pick-nightly-next-signer.md)
- `continue-on-error`: [2026-11-28-pick-nightly-next-signer-comments.md](../2026-11-28-pick-nightly-next-signer-comments.md)
- `hedge_host`: [hedge-host-steps-pick-outputs-hedge-host.md](../hedge-host-steps-pick-outputs-hedge-host.md)
- step `Take a CI pool token over the routing App (pick-spare-token)`: [2026-11-26-pick-nightly-next-signer-1.md](../2026-11-26-pick-nightly-next-signer-1.md)
- step `Take a CI pool token over the routing App (pick-spare-token)`, `env`: [2026-11-30-ci-pool-tokens.md](../2026-11-30-ci-pool-tokens.md)
- step `Mint a live runner read token for the pick (pick-live-runners-token)`: [nightly-workflow-notes.md#note-56](../../nightly-workflow-notes.md#note-56)
