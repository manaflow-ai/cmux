# timeout-minutes

Where: nightly.yml, job `sentry-dsyms-nightly`, its `timeout-minutes`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

At most 60 min off the build path (tests/test_nightly_background_steps.py): the parallel download's
45-min budget, with the spare pool tokens tried first, leaves room for the fallback and the upload.
