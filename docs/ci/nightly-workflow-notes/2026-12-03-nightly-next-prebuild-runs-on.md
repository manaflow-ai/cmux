# runs-on

Where: nightly.yml, job `nightly-next-prebuild`, its `runs-on`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

Since 2026-12-08 the job runs on the owned nightly-only build pool (`vars.CI_NIGHTLY_ONLY_RUNNER`, else
`glaeda-nightly-only-m4pro`), not on the signer Mac's compile guest, so the signer Macs only sign
(docs/ci/nightly-workflow-notes/2026-12-08-nightly-next-compile-off-signer.md). The pool is never a shared or hosted runner.
