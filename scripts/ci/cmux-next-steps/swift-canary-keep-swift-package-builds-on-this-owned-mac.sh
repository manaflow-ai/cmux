#!/usr/bin/env bash
# cmux-next.yml swift-canary: "Keep Swift package builds on this owned Mac".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 scripts/ci/owned_spm_scratch.py link "$GITHUB_WORKSPACE"
python3 scripts/ci/swiftpm_prefetch_binary_artifacts.py --package-path Packages/macOS/CmuxNext
python3 scripts/ci/github_fetch_auth.py || true
