# nightly.yml, job `build-nightly-inputs`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-9](../../nightly-workflow-notes.md#note-9)
- step `Check out the build source from the host's git mirror`: [2026-11-28-build-nightly-inputs-comments.md](../2026-11-28-build-nightly-inputs-comments.md)
- step `Check out the build source from the host's git mirror`: [2026-12-05-nightly-source-from-the-host-mirror.md](../2026-12-05-nightly-source-from-the-host-mirror.md)
- step `&nightly-source-download-first`, `if`: [2026-12-10-the-name-is-the-one-the-upload-used-pass-l1120.md](../2026-12-10-the-name-is-the-one-the-upload-used-pass-l1120.md)
- step `Download the build source (again, longer bound)`: [nightly-source-download.md](../nightly-source-download.md)
- step `&checkout-build-ref`, `continue-on-error`: [2026-12-10-a-failed-checkout-gets-one-clean-retry-b-l1141.md](../2026-12-10-a-failed-checkout-gets-one-clean-retry-b-l1141.md)
