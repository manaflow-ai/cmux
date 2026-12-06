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

# --require-security-flags (CMUX-2537): positively requires V8 sandbox,
# Device Bound Session Credentials, desktop Safe Browsing mode == 1 (rejecting
# Android mode 2 and quoted strings), a consistent security_flags object (with
# hardware_sandboxing metadata), and a valid ct_log_list_timestamp in archive.json.
mkdir -p "$work/sec-good-1" "$work/sec-sb-2" "$work/sec-sb-str" "$work/sec-missing-v8" "$work/sec-missing-dbsc" \
  "$work/sec-missing-sb" "$work/sec-bool-sb" "$work/sec-bad-sb" "$work/sec-missing-block" \
  "$work/sec-divergent" "$work/sec-missing-hw" "$work/sec-missing-ct" "$work/sec-bad-ct" \
  "$work/sec-naive-ct" "$work/sec-nonutc-ct" "$work/sec-hw-divergent" "$work/sec-hw-bool-int" \
  "$work/sec-v8-str" "$work/sec-dbsc-int"
cat > "$work/sec-good-1/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","ct_log_list_version":"97.3","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"arm_control_flow_integrity":"none"},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{"arm_control_flow_integrity":"none"}}}
JSON
cat > "$work/sec-sb-2/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":2},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":2,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-sb-str/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":"1"},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-missing-v8/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-missing-dbsc/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-missing-sb/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-bool-sb/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":true},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-bad-sb/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":3},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":3,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-missing-block/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1}}
JSON
cat > "$work/sec-divergent/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":false,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-missing-hw/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1}}
JSON
cat > "$work/sec-missing-ct/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-bad-ct/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"not-a-timestamp","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-naive-ct/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-nonutc-ct/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12+05:30","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-hw-divergent/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"enable_cet_shadow_stack":false},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{"enable_cet_shadow_stack":true}}}
JSON
cat > "$work/sec-hw-bool-int/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"enable_cet_shadow_stack":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{"enable_cet_shadow_stack":true}}}
JSON
cat > "$work/sec-v8-str/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":"true","enable_bound_session_credentials":true,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON
cat > "$work/sec-dbsc-int/archive.json" <<'JSON'
{"type":"minimal","name":"n","cmux_ref":"r","ct_log_list_timestamp":"2026-11-16T13:35:12Z","gn_args":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":1,"safe_browsing_mode":1},"security_flags":{"dcheck_always_on":false,"v8_enable_sandbox":true,"enable_bound_session_credentials":true,"safe_browsing_mode":1,"hardware_sandboxing":{}}}
JSON

/usr/bin/python3 "$check" "$work/sec-good-1" --require --require-security-flags 2>/dev/null || fail "sec-good-1 refused"
/usr/bin/python3 "$check" "$work/sec-good-1" --require-security-flags 2>/dev/null || fail "sec-good-1 refused without explicit --require"
if /usr/bin/python3 "$check" "$work/sec-good-1" --bogus-flag 2>/dev/null; then fail "unknown flag accepted"; fi
for kind in off good-explicit sec-sb-2 sec-sb-str sec-missing-v8 sec-missing-dbsc sec-missing-sb sec-bool-sb sec-bad-sb sec-missing-block sec-divergent sec-missing-hw sec-missing-ct sec-bad-ct sec-naive-ct sec-nonutc-ct sec-hw-divergent sec-hw-bool-int sec-v8-str sec-dbsc-int; do
  if /usr/bin/python3 "$check" "$work/$kind" --require --require-security-flags 2>/dev/null; then
    fail "--require-security-flags accepted $kind"
  fi
done
echo "cef-build-flags: ok"
