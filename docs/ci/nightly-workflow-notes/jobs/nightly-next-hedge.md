# nightly.yml, job `nightly-next-hedge`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `environment`: [environment.md](../environment.md)
- `runs-on`: [2026-12-12-nightly-next-hedge.md](../2026-12-12-nightly-next-hedge.md)
- step *claim-publication-mac: [2026-12-13-nightly-next-hedge-l8088.md](../2026-12-13-nightly-next-hedge-l8088.md)
- step `Restore Zig packages`: [restore-zig-packages.md](../restore-zig-packages.md)
