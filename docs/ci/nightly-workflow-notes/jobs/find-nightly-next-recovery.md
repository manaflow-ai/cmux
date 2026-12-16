# nightly.yml, job `find-nightly-next-recovery`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `runs-on`: [2026-11-28-find-nightly-next-recovery-comments.md](../2026-11-28-find-nightly-next-recovery-comments.md)
- `environment`: [2026-11-26-find-nightly-next-recovery-2.md](../2026-11-26-find-nightly-next-recovery-2.md)
- `sign_owned`: [2026-11-26-find-nightly-next-recovery-1.md](../2026-11-26-find-nightly-next-recovery-1.md)
- step `Pick a drained owned Mac for the recovery jobs`: [2026-11-26-find-nightly-next-recovery-pick-a-drained-owned-mac-for-the-.md](../2026-11-26-find-nightly-next-recovery-pick-a-drained-owned-mac-for-the-.md)
- step *set-up-node: [2026-12-14-recover-nightly-next-off-signer.md](../2026-12-14-recover-nightly-next-off-signer.md)
- step `Stage the pending notarizations for the signer`: [2026-12-15-recover-gh-calls-off-signer.md](../2026-12-15-recover-gh-calls-off-signer.md)
