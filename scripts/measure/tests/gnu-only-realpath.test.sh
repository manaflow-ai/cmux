#!/usr/bin/env bash
# No script that can run on a Mac calls realpath with a GNU-only flag (-m, -e, -s, --relative-to, ...): macOS's
# realpath takes only -q, and replay-under-load.sh's `realpath -m` killed a Mac fleet step at its first path flag
# (2026-11-30, step 5ca89cc230ba3684342d935c: "realpath: illegal option -- m"). Use realpath_m (python3) instead.
# Linux-only guest images (images/) are exempt.
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2
hits="$(git grep -nE '(^|[^_[:alnum:]])realpath +-(-?[a-pr-zA-Z])' -- '*.sh' '*.bash' 'scripts/**' ':!images/**' ':!scripts/measure/tests/gnu-only-realpath.test.sh' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
if [ -n "$hits" ]; then
  echo "FAIL: GNU-only realpath flags (macOS realpath takes only -q); use realpath_m:"; echo "$hits"; exit 1
fi
# The helper resolves a path that does not exist, from the caller's directory, as realpath -m did.
realpath_m() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
got="$(cd "$t" && realpath_m missing/x.json)"; want="$(cd "$t" && pwd -P)/missing/x.json"
[ "$got" = "$want" ] || { echo "FAIL realpath_m: $got != $want"; exit 1; }
echo PASS
