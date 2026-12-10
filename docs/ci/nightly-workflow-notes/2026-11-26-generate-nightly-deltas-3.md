# nightly.yml: job `generate-nightly-deltas`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Runs on the nightly-only Mac pool (never Blacksmith). The keyless prebuild supplies BinaryDelta artifacts, and this
job uses its per-job Sparkle key environment to sign the deltas and revised appcast. Optional: a failed or refused
delta never fails the run or holds the feed. NIGHTLY_DELTAS=off skips them.
