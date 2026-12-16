# nightly.yml, job `decide`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `runs-on`: [2026-11-28-decide-comments.md](../2026-11-28-decide-comments.md)
- `should_build`: [2026-12-06-decide-no-build-when-no-app-input-changed.md](../2026-12-06-decide-no-build-when-no-app-input-changed.md)
- `rc_dry_run`: [2026-12-11-rc-dry-name-the-rc-build.md](../2026-12-11-rc-dry-name-the-rc-build.md)
- `node_version`: [2026-12-03-decide-node-version.md](../2026-12-03-decide-node-version.md)
- step `Bring the mirror-checkout action from the host's git mirror`: [2026-11-26-decide-check-out-the-next-decision-helper.md](../2026-11-26-decide-check-out-the-next-decision-helper.md)
- step `Bring the mirror-checkout action from the host's git mirror`: [2026-12-03-tui-client-mirror-action.md](../2026-12-03-tui-client-mirror-action.md)
- step `&bring-mirror-checkout-action`, `id`: [2026-12-13-decide-l491.md](../2026-12-13-decide-l491.md)
- step `Hand this run's ci-infra/stable commit to later jobs`, `shell`: [2026-12-11-one-ci-infra-ref-per-run.md](../2026-12-11-one-ci-infra-ref-per-run.md) (zero network: the fleet git mirror)
- step `Take a CI pool token over the routing App (decide-spare-token)`: [2026-11-26-decide-1.md](../2026-11-26-decide-1.md)
- step `Take a CI pool token over the routing App (decide-spare-token)`, `POOL_TOKENS`: [2026-11-30-ci-pool-tokens.md](../2026-11-30-ci-pool-tokens.md)
- step `Decide whether a nightly build is needed`, `RC_DRY`: [2026-12-13-decide-l619.md](../2026-12-13-decide-l619.md)
- step `Shadow the app-input digest`: [2026-11-26-decide-shadow-the-app-input-digest.md](../2026-11-26-decide-shadow-the-app-input-digest.md)
- step `Refuse an update that could drop saved cookies or passwords`: [2026-12-09-decide-refuse-an-update-that-drops-saved-data.md](../2026-12-09-decide-refuse-an-update-that-drops-saved-data.md)
- step `&drop-mirror-borrowing-git-store`, `if`: [2026-12-13-decide-l669.md](../2026-12-13-decide-l669.md)
