#!/usr/bin/env bash
# cmux-next.yml checks: "Ghostty resources bundle".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
bash scripts/ci/init-submodule.sh ghostty-next
bash scripts/cmux-next/tests/bundle-ghostty-resources.test.sh
# Why: 2026-11-24-checks-41.md
bash scripts/cmux-next/tests/bundle-resources-layout.test.sh
