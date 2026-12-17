# nightly.yml, job `published-build`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-22](../../nightly-workflow-notes.md#note-22)
- `runs-on`: [2026-11-26-published-build.md](../2026-11-26-published-build.md)
- `timeout-minutes`: [2026-11-28-published-build-comments.md](../2026-11-28-published-build-comments.md)
- line `- if: *same-if-70`: [steps-run-scripts-outputs-ok-true-steps-mirror-s.md](../steps-run-scripts-outputs-ok-true-steps-mirror-s.md)
- step `Name the run that published`: [2026-11-26-published-build-2.md](../2026-11-26-published-build-2.md)
- step `Read the published build back from the live feed`: [2026-11-26-published-build-read-the-published-build-back-from-the-live-.md](../2026-11-26-published-build-read-the-published-build-back-from-the-live-.md)
