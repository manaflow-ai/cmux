#!/usr/bin/env bash
# Browser setup as ci.sh does it, then the whole-view resize bisect (bisect.ts). Arguments go to it.
#   cmux-ci test --setup playwright --timeout 1800 --not-tests -- bash webviews/bench/pane-resize-drag/bisect-ci.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
if [ "${GITHUB_ACTIONS:-}" != true ]; then
  playwright_version="$(python3 -c 'import json; print(json.load(open("package.json"))["devDependencies"]["playwright"])' 2> /dev/null || echo unknown)"
  export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-${CMUX_CI_CACHE_DIR:-$HOME/.cache/cmux-ci}/playwright-$playwright_version}"
  ./node_modules/.bin/playwright install webkit
fi
if [ -z "${CMUX_CHROME_HEADLESS_SHELL:-}" ] && [ -x ../scripts/ci/ensure-system-chrome.sh ]; then
  chrome_out="$(../scripts/ci/ensure-system-chrome.sh --optional || true)"
  shell_line="$(printf '%s\n' "$chrome_out" | grep '^CMUX_CHROME_HEADLESS_SHELL=' | tail -1 || true)"
  [ -n "$shell_line" ] && export CMUX_CHROME_HEADLESS_SHELL="${shell_line#CMUX_CHROME_HEADLESS_SHELL=}"
fi
echo "host: cpus=$(getconf _NPROCESSORS_ONLN) load=$(cat /proc/loadavg)"
status=0
bun bench/pane-resize-drag.bench.ts --bisect "$@" || status=$?
echo "host: cpus=$(getconf _NPROCESSORS_ONLN) load=$(cat /proc/loadavg) (after)"
exit "$status"
