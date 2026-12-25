# nightly.yml, job `build-nightly-remote-daemon`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [2026-11-26-build-nightly-remote-daemon-1.md](../2026-11-26-build-nightly-remote-daemon-1.md)
- `if`: [2026-11-28-build-nightly-remote-daemon-comments.md](../2026-11-28-build-nightly-remote-daemon-comments.md)
- step `&x51`, `go-version-file`: [2026-11-26-build-nightly-remote-daemon-checkout-build-ref.md](../2026-11-26-build-nightly-remote-daemon-checkout-build-ref.md)
