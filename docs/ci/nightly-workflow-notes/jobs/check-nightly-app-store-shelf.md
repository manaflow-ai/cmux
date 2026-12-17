# nightly.yml, job `check-nightly-app-store-shelf`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [docs/ci/nightly-workflow-notes.md#note-52](../../nightly-workflow-notes.md#note-52)
- `runs-on`: [s-on-github-repository-owner-manaflow-ai-ubuntu-.md](../s-on-github-repository-owner-manaflow-ai-ubuntu-.md)
- step `Checkout build ref`: nightly 47451759537: retry checkout once after a loaded-runner write/unpack failure.
- step `Keep the shelf build in the runner's stable target dir`: [2026-12-10-shelf-stable-target-dir.md](../2026-12-10-shelf-stable-target-dir.md)
- step `Every Discover listing installs and shows something, on the build commit`: [2026-12-10-bounded-below-the-job-s-45-a-build-that-l2856.md](../2026-12-10-bounded-below-the-job-s-45-a-build-that-l2856.md)
