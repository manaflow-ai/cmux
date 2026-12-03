# nightly.yml: job `publish-nightly`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

cmux-bot only: the routing App key stays in the routing jobs (tests/test_nightly_sign_runner.py
SnapshotReadToken); with no token the fetch warns and the notes go out unfiltered.
