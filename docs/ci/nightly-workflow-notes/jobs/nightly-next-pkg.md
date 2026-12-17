# nightly.yml, job `nightly-next-pkg`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-pick-nightly-next-signer-2.md](../2026-11-26-pick-nightly-next-signer-2.md)
- step `Download published variant`: [2026-12-14-nightly-next-pkg-off-the-signer.md](../2026-12-14-nightly-next-pkg-off-the-signer.md)
- step `Import signing cert for the .pkg`: [2026-11-28-nightly-next-pkg-comments.md](../2026-11-28-nightly-next-pkg-comments.md)
