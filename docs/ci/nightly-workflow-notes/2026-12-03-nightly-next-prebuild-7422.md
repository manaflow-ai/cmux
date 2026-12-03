# nightly.yml: job `nightly-next-prebuild`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The if above runs it only on a pick's guest pin; the label alone is the same owned compile-guest pool, never a
shared or hosted runner, so an empty output cannot route it anywhere else (nightly-next-one reads its pin so too).
