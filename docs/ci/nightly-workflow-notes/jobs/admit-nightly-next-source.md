# nightly.yml, job `admit-nightly-next-source`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- step `&reserve-next-build-source`, `ADMIT_PUBLISHED_EVERY_S`: [admit-published-every-s-300.md](../admit-published-every-s-300.md)
- step `&reserve-next-build-source`, `run`: [block-6602.md](../block-6602.md)
