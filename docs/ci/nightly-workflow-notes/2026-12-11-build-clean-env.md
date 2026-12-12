# nightly.yml: build-clean-env

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The build-anywhere rule (signer-service.md): where the build ran, as the signer's admit reads it. The nightly
pool never takes pull request jobs; the warm-slot machinery sets vars.NIGHTLY_NEXT_BUILD_CLEAN_ENV once the
build runs on a fresh warm-slot clone elsewhere.
