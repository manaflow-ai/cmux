# nightly.yml, job `published-in`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-published-in-3.md](../2026-11-26-published-in-3.md)
- `runs-on`: [2026-11-26-published-in-1.md](../2026-11-26-published-in-1.md)
- `timeout-minutes`: [2026-11-26-published-in-2.md](../2026-11-26-published-in-2.md)
- step `Checkout the scripts at the build commit (host git mirror)`: [checkout-the-scripts-at-the-build-commit-host-gi.md](../checkout-the-scripts-at-the-build-commit-host-gi.md)
- step `Fetch the published span`, `env`: [2026-11-28-published-in-comments.md](../2026-11-28-published-in-comments.md)
- step `Mint the comments' App token`, `id`: [2026-11-30-published-in-bounded.md](../2026-11-30-published-in-bounded.md)
