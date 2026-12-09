# runs-on

Where: nightly.yml, job `resolve-nightly-ghostty-cli-helper`, its `runs-on`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

It reads NIGHTLY_HELPER_LOOKUP_TOKEN (#60803) in the ci-routing-agent environment, so it is a credentialed
control: decide's nightly-only route, never cmux-linux, which pull request jobs share (test_nightly_trusted_routing.py).
