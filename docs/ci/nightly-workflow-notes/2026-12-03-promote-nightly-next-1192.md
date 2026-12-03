# nightly.yml: job `promote-nightly-next`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Last, whatever failed: the next job on this mini finds none of this job's tokens or files. Tokens
live in env and in the runner temp dir (gh_app_token.sh's wrapper state); files in the workspace.
