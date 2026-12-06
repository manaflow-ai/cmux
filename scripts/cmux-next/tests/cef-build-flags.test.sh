#!/usr/bin/env bash
# cef_build_flags.py reads a CEF folder's archive.json (written by the fork's
# build-cmux-cef.sh, cmux.17 and later) and checks that the framework was
# built with dcheck_always_on = false: with DCHECKs on, a DCHECK that web
# content reaches aborts the app (plans/cmux-next/crash-elimination.md).
# Without --require it only warns (frameworks before cmux.17 have no
# gn_args); with --require it refuses.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/../cef_build_flags.py"
work="$(mktemp -d "${TMPDIR:-/tmp}/cef-build-flags.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/off" "$work/on" "$work/old"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"is_official_build":false}}' > "$work/off/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"is_official_build":false}}' > "$work/on/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r"}' > "$work/old/archive.json"

/usr/bin/python3 "$check" "$work/off" --require 2>/dev/null || fail "a DCHECK-off framework was refused"
/usr/bin/python3 "$check" "$work/off" 2>"$work/err" || fail "a DCHECK-off framework failed without --require"
[[ ! -s "$work/err" ]] || fail "a DCHECK-off framework printed a warning"
for kind in on old; do
  if /usr/bin/python3 "$check" "$work/$kind" --require 2>/dev/null; then fail "--require accepted the $kind framework"; fi
  /usr/bin/python3 "$check" "$work/$kind" 2>"$work/err" || fail "the $kind framework failed without --require"
  grep -q "warning: " "$work/err" || fail "no warning for the $kind framework"
done
if /usr/bin/python3 "$check" "$work/missing" --require 2>/dev/null; then fail "--require accepted a folder without archive.json"; fi

# Security-critical GN args must never be explicitly disabled (V8 sandbox,
# Safe Browsing, Device Bound Session Credentials), including stringified values
# written by cmux_cef_archive.py (e.g. "safe_browsing_mode": "0").
mkdir -p "$work/no-v8-sandbox" "$work/no-v8-str" "$work/no-safebrowsing" "$work/no-safebrowsing-str" \
  "$work/no-safebrowsing-bool" "$work/no-dbsc" "$work/no-dbsc-str" "$work/dcheck-zero" \
  "$work/bad-json-type" "$work/good-explicit" "$work/good-str"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":false}}' > "$work/no-v8-sandbox/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":"false"}}' > "$work/no-v8-str/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"safe_browsing_mode":0}}' > "$work/no-safebrowsing/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"safe_browsing_mode":"0"}}' > "$work/no-safebrowsing-str/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"safe_browsing_mode":false}}' > "$work/no-safebrowsing-bool/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"enable_bound_session_credentials":false}}' > "$work/no-dbsc/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"enable_bound_session_credentials":"false"}}' > "$work/no-dbsc-str/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":0}}' > "$work/dcheck-zero/archive.json"
echo '[]' > "$work/bad-json-type/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"safe_browsing_mode":1,"enable_bound_session_credentials":true}}' > "$work/good-explicit/archive.json"
echo '{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"safe_browsing_mode":"1"}}' > "$work/good-str/archive.json"

/usr/bin/python3 "$check" "$work/good-explicit" --require 2>/dev/null || fail "explicitly enabled security flags were refused"
/usr/bin/python3 "$check" "$work/good-str" --require 2>/dev/null || fail "stringified safe_browsing_mode=1 was refused"
for kind in no-v8-sandbox no-v8-str no-safebrowsing no-safebrowsing-str no-safebrowsing-bool no-dbsc no-dbsc-str dcheck-zero bad-json-type; do
  if /usr/bin/python3 "$check" "$work/$kind" --require 2>/dev/null; then fail "--require accepted $kind"; fi
  /usr/bin/python3 "$check" "$work/$kind" 2>"$work/err" || fail "$kind failed without --require"
  grep -q "warning: " "$work/err" || fail "no warning for $kind"
done
echo "cef-build-flags: ok"
