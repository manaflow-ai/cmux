# nightly.yml: nightly-next-one source adoption uses checked-out tooling

`nightly-next-one` starts on an owned Mac with no root checkout. Its publication tooling is checked out at
`.publish-tooling` before source adoption, while the warm build checkout is intentionally deferred until after the
reservation is adopted. The adoption step used `scripts/ci/...`, so runs 48648034011 and 48646178232 stopped at
`inline-25-adopt-the-nightly-build-source.sh: No such file or directory` and skipped the entire build and publish
path. Calling the script through `.publish-tooling` uses the checkout that is already present and lets the warm
checkout proceed, avoiding a failed nightly and its retry or manual recovery.

Detector: `tests/test_nightly_workflow_scripts_before_checkout.py` asserts that the adoption step invokes the pinned
publication-tooling copy.
