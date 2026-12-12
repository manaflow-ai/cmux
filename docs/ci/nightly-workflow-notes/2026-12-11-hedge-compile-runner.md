# 2026-12-11-hedge-compile-runner

Where: `.github/workflows/nightly.yml`, the nightly-next hedge compile job: its `runs-on`.

The signers only sign (docs/ci/nightly-workflow-notes/2026-12-09-nightly-next-signer-split.md): the hedge compile runs on the nightly build pool, beside nightly-next-build, never on a signer, so it needs no whole-Mac signing claim.
