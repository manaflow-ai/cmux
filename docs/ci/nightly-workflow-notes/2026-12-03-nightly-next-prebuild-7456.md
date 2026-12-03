# nightly.yml: job `nightly-next-prebuild`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Restore only: the guest reads nightly-next-one's Zig and helper caches and saves none, so this job adds no
cache save beyond the ones nightly-next-one already makes (tests/test_ci_no_run_scoped_cache_keys.py).
