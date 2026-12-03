# nightly.yml: job `prepare-nightly-variant-primary`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Self-hosted macOS runners reuse the workspace. A job cancelled or
killed mid-checkout can leave a stale .git/modules/*/index.lock that
fails every later submodule checkout (e.g. ghostty). Clear them first.
