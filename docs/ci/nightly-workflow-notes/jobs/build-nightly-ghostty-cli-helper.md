# nightly.yml, job `build-nightly-ghostty-cli-helper`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- `if`: [2026-11-28-build-nightly-ghostty-cli-helper-comments.md](../2026-11-28-build-nightly-ghostty-cli-helper-comments.md)
- `runs-on`: [docs/ci/nightly-workflow-notes.md#note-23](../../nightly-workflow-notes.md#note-23)
- step `Select the SDK of the selected Xcode`: [2026-11-26-build-nightly-ghostty-cli-helper-checkout-helper-ref-2.md](../2026-11-26-build-nightly-ghostty-cli-helper-checkout-helper-ref-2.md)
- step `Install Zig`: [2026-11-26-build-nightly-ghostty-cli-helper-checkout-helper-ref.md](../2026-11-26-build-nightly-ghostty-cli-helper-checkout-helper-ref.md)
- step `Cache Zig packages`: [2026-12-10-restore-only-no-save-nothing-restored-th-l976.md](../2026-12-10-restore-only-no-save-nothing-restored-th-l976.md)
- step `Strip the Ghostty CLI helper`: [2026-11-26-build-nightly-ghostty-cli-helper-1.md](../2026-11-26-build-nightly-ghostty-cli-helper-1.md)
- step `&x6`, `overwrite`: [2026-12-10-a-re-run-of-pick-nightly-build-runner-re-l1058.md](../2026-12-10-a-re-run-of-pick-nightly-build-runner-re-l1058.md)
- step `&x6`, `overwrite`: [2026-11-26-build-nightly-ghostty-cli-helper-upload-ghostty-cli-helper-r.md](../2026-11-26-build-nightly-ghostty-cli-helper-upload-ghostty-cli-helper-r.md)
- step `Upload cmux-next license trees`: [2026-11-26-build-nightly-ghostty-cli-helper-upload-cmux-next-license-tr.md](../2026-11-26-build-nightly-ghostty-cli-helper-upload-cmux-next-license-tr.md)
- step `Upload cmux-next license trees`, `overwrite`: [2026-12-10-a-re-run-of-pick-nightly-build-runner-re-l1085.md](../2026-12-10-a-re-run-of-pick-nightly-build-runner-re-l1085.md)
- step `Upload cmux-next license trees`, `overwrite`: [2026-11-26-build-nightly-ghostty-cli-helper-upload-cmux-next-license-tr-2.md](../2026-11-26-build-nightly-ghostty-cli-helper-upload-cmux-next-license-tr-2.md)
