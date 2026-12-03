# nightly.yml: job `promote-nightly-next`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Before any checkout or secret: an earlier job's files (a DMG, a feed, notes) never reach this one.
The runner empties its temp dir itself; the workspace stays between jobs on an owned Mac.
