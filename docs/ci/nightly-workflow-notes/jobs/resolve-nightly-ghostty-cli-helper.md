# nightly.yml, job `resolve-nightly-ghostty-cli-helper`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-refresh-test-compilation-cache-1.md](../2026-11-26-refresh-test-compilation-cache-1.md)
- `runs-on`: [2026-12-03-ghostty-helper-runs-on.md](../2026-12-03-ghostty-helper-runs-on.md)
- step `&x1`, `GH_TOKEN`: [2026-11-28-resolve-nightly-ghostty-cli-helper-comments.md](../2026-11-28-resolve-nightly-ghostty-cli-helper-comments.md)
