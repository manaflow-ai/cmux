#!/usr/bin/env bash
# reload.sh builds with the fleet compile cache where the Mac carries the fleet-cas node: a warm
# dev slot's package modules then replay what CI's builds compiled. The app targets stay off, as in
# CI. Without the node (a developer's Mac) nothing changes; CMUX_RELOAD_COMPILATION_CACHE=0 turns it off.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/scripts/ci/fleet-compilation-cache.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Use the real function, not a copy.
eval "$(awk '/^reload_compilation_cache_settings\(\) \{/,/^}/' "$ROOT/scripts/reload.sh")"
declare -F reload_compilation_cache_settings >/dev/null \
  || fail "reload_compilation_cache_settings not found in reload.sh"

# A stand-in fleet-cas node under a short root (a Unix socket path has a length limit).
tmp="$(mktemp -d /tmp/rfcc.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/dd"
cat > "$tmp/bin/fleet-cas-settings.sh" <<SH
#!/bin/sh
echo COMPILATION_CACHE_ENABLE_PLUGIN=YES
echo COMPILATION_CACHE_REMOTE_SERVICE_PATH=\$1
SH
chmod +x "$tmp/bin/fleet-cas-settings.sh"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$tmp/fleet-cas.sock"
export CMUX_FLEET_CAS_ROOT="$tmp"
unset CMUX_FLEET_CAS_SETTINGS CMUX_FLEET_CAS_SOCKET CMUX_RELOAD_COMPILATION_CACHE CMUX_CI_DISABLE_COMPILATION_CACHE CMUX_CI_FLEET_CACHE_OFF

out="$(reload_compilation_cache_settings "$HELPER" "$tmp/dd")"
for want in \
  'COMPILATION_CACHE_ENABLE_CACHING=$(CMUX_RELOAD_COMPILATION_CACHE_$(TARGET_NAME):default=YES)' \
  CMUX_RELOAD_COMPILATION_CACHE_cmux=NO \
  CMUX_RELOAD_COMPILATION_CACHE_CmuxNextApp=NO \
  COMPILATION_CACHE_ENABLE_PLUGIN=YES \
  "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$tmp/fleet-cas.sock" \
  "COMPILATION_CACHE_CAS_PATH=$tmp/cas" \
  SWIFT_ENABLE_PREFIX_MAPPING=YES; do
  grep -qxF -- "$want" <<< "$out" || fail "with the fleet-cas node the build must set $want; got: $out"
done
grep -q "^SWIFT_OTHER_PREFIX_MAPPINGS=.*$tmp/dd=/^dd" <<< "$out" \
  || fail "the build's DerivedData must be mapped (CMUX_FLEET_CAS_DERIVED_DATA); got: $out"

# Off: by request, or on a Mac without the node.
[[ -z "$(CMUX_RELOAD_COMPILATION_CACHE=0 reload_compilation_cache_settings "$HELPER" "$tmp/dd")" ]] \
  || fail "CMUX_RELOAD_COMPILATION_CACHE=0 must leave the build as it was"
[[ -z "$(CMUX_FLEET_CAS_SOCKET="$tmp/none.sock" reload_compilation_cache_settings "$HELPER" "$tmp/dd")" ]] \
  || fail "a Mac without the fleet-cas socket must build as before"

# The build must take its settings from the function, with its DerivedData.
grep -Fq 'done < <(reload_compilation_cache_settings "$SCRIPT_DIR/ci/fleet-compilation-cache.sh" "$DERIVED_DATA")' "$ROOT/scripts/reload.sh" \
  || fail "reload.sh does not add reload_compilation_cache_settings to its xcodebuild arguments"

echo "PASS: reload.sh builds with the fleet compile cache where the node is, app targets off"
