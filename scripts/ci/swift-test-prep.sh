#!/usr/bin/env bash
# cmux-next.yml swift test, "Select Xcode": pick Xcode, set the job deadline, and require a console user (the suites
# open windows). One script so the workflow file does not grow (tests/test_ci_workflow_file_size.py).
set -e
./scripts/select-ci-xcode.sh
bash scripts/ci/job_deadline.sh --set 175
bash scripts/ci/require-console-user.sh
