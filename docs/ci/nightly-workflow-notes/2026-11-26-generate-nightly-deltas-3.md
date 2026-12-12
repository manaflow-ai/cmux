# nightly.yml: job `generate-nightly-deltas`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The keyless prebuild supplies BinaryDelta artifacts. This job signs the deltas and revised appcast on a trusted
signer and claims the Mac before minting its release token. A failed or refused delta leaves the full DMG on the feed.
`NIGHTLY_DELTAS=off` skips the delta jobs.
