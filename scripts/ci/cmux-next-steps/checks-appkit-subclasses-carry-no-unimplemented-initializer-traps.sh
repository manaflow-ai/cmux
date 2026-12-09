#!/usr/bin/env bash
# cmux-next.yml checks: "AppKit subclasses carry no unimplemented-initializer traps".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 -I scripts/cmux-next/tests/test_check_appkit_init_traps.py
python3 -I scripts/cmux-next/check-appkit-init-traps.py --root "$GITHUB_WORKSPACE"
# macOS 14.0 sends -addChildWindow:ordered: a nil child; a nonnull Swift override ended the app at launch.
python3 -I scripts/cmux-next/tests/test_check_appkit_nil_arguments.py
python3 -I scripts/cmux-next/check-appkit-nil-arguments.py --root "$GITHUB_WORKSPACE"
