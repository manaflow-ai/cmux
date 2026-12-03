# nightly.yml: job `resolve-nightly-ghostty-cli-helper`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

It reads NIGHTLY_HELPER_LOOKUP_TOKEN (#60803) in the ci-routing-agent environment, so it is a credentialed
control: decide's nightly-only route, never cmux-linux, which pull request jobs share (test_nightly_trusted_routing.py).
