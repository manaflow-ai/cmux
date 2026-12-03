# node_version

Where: nightly.yml, job `decide`, its `node_version`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

The Node pins (.node-version, .node-version-22) of this workflow's commit: the build
jobs check out the resolved build commit, which may predate a pin change.
