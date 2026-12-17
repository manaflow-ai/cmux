# nightly.yml: last-whatever-failed-the-next-job-on-thi

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Last, whatever failed: the next job on this mini finds none of this job's tokens or files. Tokens
live in env and in the runner temp dir (gh_app_token.sh's wrapper state); files in the workspace.
