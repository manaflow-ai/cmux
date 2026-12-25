# nightly.yml, job `prepare-nightly-variant`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-11-26-prepare-nightly-variant-primary-4.md](../2026-11-26-prepare-nightly-variant-primary-4.md)
- `if`: [2026-11-26-prepare-nightly-variant-2.md](../2026-11-26-prepare-nightly-variant-2.md)
- `if`: [2026-12-13-prepare-nightly-variant-l3318.md](../2026-12-13-prepare-nightly-variant-l3318.md)
- `runs-on`: [2026-11-28-prepare-nightly-variant-comments.md](../2026-11-28-prepare-nightly-variant-comments.md)
- step *download-signing-inputs-paralle: [2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-3.md](../2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-3.md)
- step *download-nightly-ghostty-license-trees: [2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-4.md](../2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-4.md)
- step *inject-nightly-ghostty-licenses: [2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-2.md](../2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-2.md)
- step *verify-shipped-libintl-has-its: [2026-11-26-prepare-nightly-variant-1.md](../2026-11-26-prepare-nightly-variant-1.md)
- step *record-prepared-app-digest: [2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-5.md](../2026-11-26-prepare-nightly-variant-reuse-a-successful-primary-preparati-5.md)
