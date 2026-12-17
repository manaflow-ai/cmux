# nightly.yml, job `verify-signed-nightly`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [2026-11-26-verify-signed-nightly-1.md](../2026-11-26-verify-signed-nightly-1.md)
- `if`: [2026-11-28-verify-signed-nightly-comments.md](../2026-11-28-verify-signed-nightly-comments.md)
- `runs-on`: [2026-11-26-verify-signed-nightly-2.md](../2026-11-26-verify-signed-nightly-2.md)
- step `Empty the signed app and daemon asset download directories`: [2026-12-13-nightly-next-one-empty-downloads.md](../2026-12-13-nightly-next-one-empty-downloads.md)
- step `Verify version surfaces`: [2026-11-26-verify-signed-nightly-download-signed-app.md](../2026-11-26-verify-signed-nightly-download-signed-app.md)
- step `Verify signed app entitlements`: [2026-11-26-verify-signed-nightly-download-signed-app-2.md](../2026-11-26-verify-signed-nightly-download-signed-app-2.md)
- step `Record the verified variant`: [2026-12-11-variant-success-receipt.md](../2026-12-11-variant-success-receipt.md)
