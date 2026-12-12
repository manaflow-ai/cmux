#!/usr/bin/env bash
# cmux-next.yml checks: "Browser chrome icons".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 scripts/icons/chromium_icons.py --check
python3 scripts/icons/build_pack.py --check
python3 scripts/cmux-next/lint-browser-chrome-icons.py
python3 -I scripts/icons/check_native_symbols.py
