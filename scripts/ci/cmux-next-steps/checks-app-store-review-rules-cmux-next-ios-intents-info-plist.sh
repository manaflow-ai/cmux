#!/usr/bin/env bash
# cmux-next.yml checks: "App Store review rules (cmux-next-ios intents, Info.plist)".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 tests/test_app_store_rules.py
python3 tests/test_cmux_next_ios_test_notes_retry.py
python3 tests/test_testflight_build_checkers.py
python3 -I scripts/cmux-next/check-app-store-rules.py --source .
