# nightly.yml, job `verify-final-dmg-nightly`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `needs`: [2026-11-26-verify-final-dmg-nightly-1.md](../2026-11-26-verify-final-dmg-nightly-1.md)
- `smoked_in_job`: [2026-11-28-verify-final-dmg-nightly-comments.md](../2026-11-28-verify-final-dmg-nightly-comments.md)
- step *legacy-route-shared-5: [2026-11-26-verify-final-dmg-nightly-2.md](../2026-11-26-verify-final-dmg-nightly-2.md)
- step `Empty the final DMG download directory`: [2026-11-26-verify-final-dmg-nightly-download-final-dmg-parallel-ranges.md](../2026-11-26-verify-final-dmg-nightly-download-final-dmg-parallel-ranges.md)
- step `Empty the final DMG download directory`: [2026-12-14-empty-dmg-download-dir.md](../2026-12-14-empty-dmg-download-dir.md)
- step `Launch smoke from a fresh home`: [2026-11-26-verify-final-dmg-nightly-2.md](../2026-11-26-verify-final-dmg-nightly-2.md)
