# nightly.yml, job `resolve-nightly-cmux-tui-client`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-resolve-nightly-cmux-tui-client.md](../2026-11-26-resolve-nightly-cmux-tui-client.md)
- `environment`: [2026-11-28-resolve-nightly-cmux-tui-client-comments.md](../2026-11-28-resolve-nightly-cmux-tui-client-comments.md)
- `runs-on`: [2026-11-28-resolve-nightly-cmux-tui-client-comments.md](../2026-11-28-resolve-nightly-cmux-tui-client-comments.md)
- step `Checkout build ref`, `continue-on-error`: [2026-11-26-resolve-nightly-cmux-tui-client-checkout-build-ref.md](../2026-11-26-resolve-nightly-cmux-tui-client-checkout-build-ref.md)
- step `Build the tip while its tree publishes`, `CMUX_TUI_TREE_SEARCH_COMMITS`: [cmux-tui-tree-search-commits-300.md](../cmux-tui-tree-search-commits-300.md)
- step `Take a CI pool token over the routing App (choose-read-token)`: [2026-12-12-resolve-nightly-cmux-tui-client.md](../2026-12-12-resolve-nightly-cmux-tui-client.md)
- step `Take a CI pool token over the routing App (choose-read-token)`, `env`: [2026-11-30-ci-pool-tokens.md](../2026-11-30-ci-pool-tokens.md)
- step `Pack the build source for later jobs`: [2026-12-10-why-a-one-job-nightly-nightly-next-one-c-l2627.md](../2026-12-10-why-a-one-job-nightly-nightly-next-one-c-l2627.md)
- step `Leave the build slot to a newer nightly-next push`: [docs/ci/nightly-workflow-notes.md#note-16](../../nightly-workflow-notes.md#note-16)
- step *drop-mirror-borrowing-git-store: [2026-12-13-resolve-nightly-cmux-tui-client-l2878.md](../2026-12-13-resolve-nightly-cmux-tui-client-l2878.md)
