#!/usr/bin/env bash
# replay-qos-sweep.sh runs each arm in order, writes one reading per arm and sweep.json, and fails when an arm fails.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"  # drops inherited GIT_DIR/GIT_CONFIG redirects; turns off background maintenance
here="$(cd "$(dirname "$0")/../../.." && pwd)"
t="$(mktemp -d)"; git_fixture_trap_exit 'rm -rf "$t"'
mkdir -p "$t/scripts/measure"; cp "$here/scripts/measure/replay-qos-sweep.sh" "$t/scripts/measure/"
cat >"$t/scripts/measure/replay-under-load.sh" <<'STUB'
out=""; q=""; while [ $# -gt 0 ]; do case "$1" in --out) out="$2"; shift 2;; --load-qos) q="$2"; shift 2;; *) shift;; esac; done
echo "$q" >>"$(dirname "$out")/order"
if [ "$q" = background ] && [ -n "${FAIL_BG:-}" ]; then echo "{\"load_qos\":\"$q\",\"error\":\"x\"}" >"$out"; exit 1; fi
echo "{\"load_qos\":\"$q\",\"frame_p95_ms\":16.7}" >"$out"
STUB
git_fixture_init "$t"
(cd "$t" && bash scripts/measure/replay-qos-sweep.sh --out-dir "$t/o" >/dev/null)
[ "$(tr '\n' , <"$t/o/order")" = "default,utility,background,default," ] || { echo "FAIL order"; exit 1; }
[ "$(python3 -I -c 'import json,sys;print(",".join(a["load_qos"] for a in json.load(open(sys.argv[1]))["arms"]))' "$t/o/sweep.json")" = "default,utility,background,default" ] || { echo "FAIL sweep.json"; exit 1; }
rc=0; (cd "$t" && FAIL_BG=1 bash scripts/measure/replay-qos-sweep.sh --out-dir "$t/p" --arms utility,background >/dev/null) || rc=$?
[ "$rc" = 1 ] || { echo "FAIL exit $rc"; exit 1; }
rc=0; (cd "$t" && bash scripts/measure/replay-qos-sweep.sh --arms fast 2>/dev/null) || rc=$?
[ "$rc" = 2 ] || { echo "FAIL bad arm exit $rc"; exit 1; }
echo PASS
