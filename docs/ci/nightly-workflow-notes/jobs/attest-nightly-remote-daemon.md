# nightly.yml, job `attest-nightly-remote-daemon`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [2026-11-26-attest-nightly-remote-daemon-2.md](../2026-11-26-attest-nightly-remote-daemon-2.md)
- `if`: [cancelled-needs-decide-result-success-needs-buil.md](../cancelled-needs-decide-result-success-needs-buil.md)
- `runs-on`: [2026-11-26-attest-nightly-remote-daemon-1.md](../2026-11-26-attest-nightly-remote-daemon-1.md)
- step `Put the pinned Node on PATH`: [2026-11-26-attest-nightly-remote-daemon-put-the-pinned-node-on-path.md](../2026-11-26-attest-nightly-remote-daemon-put-the-pinned-node-on-path.md)
