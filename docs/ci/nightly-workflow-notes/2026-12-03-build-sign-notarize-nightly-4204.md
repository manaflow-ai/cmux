# nightly.yml: job `build-sign-notarize-nightly`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

nightly-next ships the deltas from its nearest earlier builds with the build itself (hq#13299).
A build tree from before it has no script: that build publishes full-only, as before.
