# nightly.yml, job `early-nightly-webviews`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-51](../../nightly-workflow-notes.md#note-51)
- `runs-on`: [2026-11-28-early-nightly-webviews-comments.md](../2026-11-28-early-nightly-webviews-comments.md)
- `red_sha`: [2026-11-26-early-nightly-webviews.md](../2026-11-26-early-nightly-webviews.md)
- `fixit_nofix`: [fixit-nofix-steps-fixit-nofix-outputs-nofix.md](../fixit-nofix-steps-fixit-nofix-outputs-nofix.md)
- step `Hand a type error with no machine fix to fixit-handoff`: [2026-12-03-webviews-type-error.md](../2026-12-03-webviews-type-error.md)
