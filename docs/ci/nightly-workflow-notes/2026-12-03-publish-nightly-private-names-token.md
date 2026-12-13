# &private-names-token

Where: nightly.yml, job `publish-nightly`, its `&private-names-token`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

cmux-bot only: the routing App key stays in the routing jobs (tests/test_nightly_sign_runner.py
SnapshotReadToken); with no token the fetch warns and the notes go out unfiltered.
