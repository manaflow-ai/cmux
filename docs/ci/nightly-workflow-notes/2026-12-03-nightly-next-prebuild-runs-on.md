# runs-on

Where: nightly.yml, job `nightly-next-prebuild`, its `runs-on`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

Since 2026-12-08 the job runs on the owned nightly-only build pool (`vars.CI_NIGHTLY_ONLY_RUNNER`, else
`glaeda-nightly-only-m4pro`), not on the signer Mac's compile guest, so the signer Macs only sign
(docs/ci/nightly-workflow-notes/2026-12-08-nightly-next-compile-off-signer.md). The pool is never a shared or hosted runner.

Since 2026-12-10 the runner comes from `pick-nightly-build-runner`'s `prebuild` output, which also runs on a
one-job nightly while `vars.NIGHTLY_NEXT_PREBUILD` is on. On attempt 1 it is the warm builder label
(nightly_build_runner.nightly_only_builder_route(): the xl builder's label while one of its runners is idle, then
the M4 Pro builder's, else the plain pool label), so the compile goes back to the Mac whose host build root
(DerivedData, compilation cache, SourcePackages) the last build left warm, without ever queueing on a busy builder.
Empty (a retry, the pick skipped or failed) falls back to the pool as before. `owned` stays empty on a one-job run, so
no other job reads the prebuild pick. Detector: tests/test_nightly_prebuild_sticky_builder.py.
