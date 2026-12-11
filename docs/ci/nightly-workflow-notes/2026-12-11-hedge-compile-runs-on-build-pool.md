# nightly.yml: the hedge compile runs on the nightly build pool

Moved out of nightly.yml to keep it under the workflow size guard (tests/test_ci_workflow_file_size.py).

The signers only sign (docs/ci/nightly-workflow-notes/2026-12-09-nightly-next-signer-split.md): the hedge compile runs on the nightly build pool, beside nightly-next-build, never on a signer, so it needs no whole-Mac signing claim.
