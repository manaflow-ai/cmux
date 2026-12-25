# nightly.yml, job `keep-published-dsyms`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-25](../../nightly-workflow-notes.md#note-25)
- `timeout-minutes`: [2026-11-28-keep-published-dsyms-comments.md](../2026-11-28-keep-published-dsyms-comments.md)
- step *pub-tooling-checkout: [pub-tooling-checkout.md](../pub-tooling-checkout.md)
- step `Mint the release App token for this job's gh calls`: [2026-11-26-recover-nightly-next-notarization-1.md](../2026-11-26-recover-nightly-next-notarization-1.md)
- step `Download the published build's dSYMs from the run that compiled it (parallel)`: [docs/ci/nightly-workflow-notes.md#note-8](../../nightly-workflow-notes.md#note-8)
- step `Wipe this job's credentials and files from the owned Mac`: [2026-12-14-publish-tooling-wipe-root.md](../2026-12-14-publish-tooling-wipe-root.md)
