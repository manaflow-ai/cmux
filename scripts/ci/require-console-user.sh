#!/usr/bin/env bash
# Fails, naming the cause, when this Mac has no console user (it sits at the login window): a job whose suites open
# windows has no screen there. Run 49857419664 (the tip Swift suite) took a mac-std runner with no console user and 35
# suites failed on `window.screen != nil` after 90 minutes. A runner with no console is a fact about the runner; say so in
# the first minute and never run the suites directly on it.
# CMUX_CONSOLE_USER_CMD replaces the read in tests.
set -u
read_user="${CMUX_CONSOLE_USER_CMD:-python3 -I scripts/cmux-next/bench_launch.py console-user}"
user="$(eval "$read_user" 2> /dev/null || true)"
if [ -z "$user" ]; then
  echo "::error title=no-console-user::runner ${CMUX_NEXT_RUNNER:-${RUNNER_NAME:-this runner}} has no console user (login window); this job's suites need a screen (window.screen != nil). It must run on a runner that has a console session."
  exit 1
fi
echo "console user: $user"
