# nightly.yml: job `sentry-dsyms-nightly`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

At most 60 min off the build path (tests/test_nightly_background_steps.py): the parallel download's
45-min budget, with the spare pool tokens tried first, leaves room for the fallback and the upload.
