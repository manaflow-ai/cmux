# nightly.yml: job `build-nightly-deltas`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`).

The keyless prebuild runs on the nightly-only Mac pool and uploads BinaryDelta artifacts without waiting for signer availability. `generate-nightly-deltas` consumes those artifacts and uses its Sparkle key environment for signing.
