# nightly.yml: publish-tooling

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

.publish-tooling: on a self-hosted runner the build tree reaches the workspace root only at the warm
checkout below; a bare scripts/ path here exits 127. nightly-sim lint:
script-before-checkout.
