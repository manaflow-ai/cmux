#!/usr/bin/env bash
# reload.sh builds with the fleet's compile cache where the Mac carries the fleet-cas node: a warm
# dev slot's package modules then read what CI's builds compiled. The app target stays off, as in
# CI (a body-only edit recompiled every app file under the cache). Without the node (a developer's
# Mac) nothing changes, and CMUX_RELOAD_COMPILATION_CACHE=0 turns it off.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Use the real function, not a copy.
eval "$(awk '/^reload_fleet_compilation_cache_settings\(\) \{/,/^}/' "$ROOT/scripts/reload.sh")"
declare -F reload_fleet_compilation_cache_settings >/dev/null \
  || fail "reload_fleet_compilation_cache_settings not found in reload.sh"

# A short root: a Unix socket path has a length limit.
tmp="$(mktemp -d /tmp/rfcc.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/fleet-cas-settings.sh" <<EOF
#!/bin/sh
echo COMPILATION_CACHE_ENABLE_PLUGIN=YES
echo COMPILATION_CACHE_REMOTE_SERVICE_PATH=\$1
echo COMPILATION_CACHE_CAS_PATH=$tmp/cas
EOF
chmod +x "$tmp/bin/fleet-cas-settings.sh"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$tmp/fleet-cas.sock"
export CMUX_FLEET_CAS_ROOT="$tmp"
unset CMUX_FLEET_CAS_SETTINGS CMUX_FLEET_CAS_SOCKET CMUX_RELOAD_COMPILATION_CACHE

out="$(reload_fleet_compilation_cache_settings)"
for want in \
  'COMPILATION_CACHE_ENABLE_CACHING=$(CMUX_RELOAD_COMPILATION_CACHE_$(TARGET_NAME):default=YES)' \
  CMUX_RELOAD_COMPILATION_CACHE_cmux=NO \
  COMPILATION_CACHE_ENABLE_PLUGIN=YES \
  "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$tmp/fleet-cas.sock" \
  "COMPILATION_CACHE_CAS_PATH=$tmp/cas" \
  SWIFT_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PREFIX_MAPPING=YES; do
  grep -qxF -- "$want" <<< "$out" || fail "with the fleet-cas node the build must set $want; got: $out"
done

# Off: by request, without the node's socket, or when the node does not answer with its settings.
[[ -z "$(CMUX_RELOAD_COMPILATION_CACHE=0 reload_fleet_compilation_cache_settings)" ]] \
  || fail "CMUX_RELOAD_COMPILATION_CACHE=0 must leave the build as it was"
[[ -z "$(CMUX_FLEET_CAS_SOCKET="$tmp/none.sock" reload_fleet_compilation_cache_settings)" ]] \
  || fail "a Mac without the fleet-cas socket must build as before"
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/fleet-cas-settings.sh"
[[ -z "$(reload_fleet_compilation_cache_settings)" ]] \
  || fail "a node that does not answer must leave the build as it was"

# The build must take its settings from the function.
grep -Fq 'done < <(reload_fleet_compilation_cache_settings)' "$ROOT/scripts/reload.sh" \
  || fail "reload.sh does not add reload_fleet_compilation_cache_settings to its xcodebuild arguments"

echo "PASS: reload.sh builds with the fleet compile cache where the node is, app target off"
