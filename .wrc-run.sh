#!/bin/bash
set -uo pipefail
cd webviews
bun install --frozen-lockfile > /tmp/wrc-install.log 2>&1 || { tail -30 /tmp/wrc-install.log; exit 3; }
keep=""
for f in $(tr ',' ' ' <<<"$1"); do [ -f "$f" ] && keep="$keep$f"$'\n' || echo "absent at this commit: $f"; done
export CMUX_WEB_TEST_FILES="$keep"
bash ../scripts/ci/run-webviews-tests.sh
