#!/usr/bin/env bash
# Return success when an Xcode log contains a stale explicit-module failure. With --print, also print the first line
# that carries one, so a note quotes a sign this file knows (scripts/ci/cmux-next-ios-sim.sh's kit tests).
set -euo pipefail

print=0
if [[ "${1:-}" == --print ]]; then
  print=1
  shift
fi
log="${1:?usage: stale-pcm-retry-needed.sh [--print] LOG}"
signs="has been modified since the (module|precompiled) file '|Failed to query serialized dependencies at '|fatal error: module file '[^']+' not found|was compiled with module cache path '"
if [[ $print -eq 1 ]]; then
  grep -m1 -E "$signs" "$log"
else
  grep -qE "$signs" "$log"
fi
