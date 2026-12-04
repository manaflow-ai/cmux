#!/usr/bin/env bash
# Picks the CI pool token (quota-goblin-9008/9009, CI_POOL_TOKEN_1/2) with the most core calls left over POOL_FLOOR
# and writes token=... to $GITHUB_OUTPUT; writes nothing when none qualifies, so the step after mints the routing App
# as before. Why: workflow mints of the build controller's routing App (manaflow-glaeda-route) spent its hour unseen
# (2026-11-29 ~20:40Z: 932/5000 left, burning 192/min). cmux#69728. RATE_LIMIT_URL is for tests.
set -u
floor="${POOL_FLOOR:-1000}"
url="${RATE_LIMIT_URL:-https://api.github.com/rate_limit}"
best=""
most=-1
for t in ${POOL_TOKENS:-}; do
  left=$(curl -fsS --max-time 10 -H "Authorization: Bearer $t" "$url" 2>/dev/null \
    | tr -d ' \n' | sed -n 's/.*"core":{[^}]*"remaining":\([0-9]*\).*/\1/p')
  if [ -n "$left" ] && [ "$left" -gt "$floor" ] && [ "$left" -gt "$most" ]; then
    best=$t
    most=$left
  fi
done
if [ -n "$best" ]; then
  echo "::add-mask::$best"
  echo "token=$best" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "CI pool token: $most core calls left" >&2
else
  echo "no CI pool token over $floor core calls left: minting the routing App" >&2
fi
