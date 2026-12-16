#!/usr/bin/env bash
# Regression guard for the fleet compiler-cache path used by PR admission.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/ci/fleet-compilation-cache.sh"
COMPILE="$ROOT_DIR/scripts/ci/compile-app-host-test-product.sh"
WORKFLOW="$ROOT_DIR/.github/workflows/ci-macos.yml"

fail() { echo "FAIL: $*" >&2; exit 1; }

# The compiler must emit the Xcode 26.6 cache remarks and use the supported
# prefix/project mapping settings so a fleet CAS entry can be read from another
# runner without enabling the crash-prone DerivedData mapping.
for setting in \
  'COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES' \
  'SWIFT_ENABLE_PREFIX_MAPPING=YES' \
  'CLANG_ENABLE_PREFIX_MAPPING=YES' \
  'SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES' \
  'CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES'; do
  grep -Fq "$setting" "$SCRIPT" || fail "$SCRIPT must pass $setting"
done

# Xcode 27.2 crashes replaying a cached batch job's diagnostics: where the
# cache is on, Swift jobs compile one file each; elsewhere batch mode stays.
batch_settings="$(CMUX_FLEET_CAS_SETTINGS=/nonexistent bash "$SCRIPT" | grep -E '^(SWIFT_ENABLE_BATCH_MODE|CMUX_CI_SWIFT_BATCH_WHEN_CACHE_)')"
[ "$batch_settings" = "$(printf '%s\n' \
  'SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))' \
  'CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO' \
  'CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES')" ] \
  || fail "$SCRIPT must turn Swift batch mode off where the compilation cache is on, got: $batch_settings"

# A moved checkout root must map too, or a dependency package's compile jobs
# miss the cache (they read the checkout outside their own project directory).
root_out="$(DEVELOPER_DIR=/nonexistent CMUX_FLEET_CAS_REPO_ROOT=/tmp/fleet-root CMUX_FLEET_CAS_ROOT=/nonexistent bash "$SCRIPT")"
for setting in 'SWIFT_OTHER_PREFIX_MAPPINGS=/tmp/fleet-root=/^repo' 'CLANG_OTHER_PREFIX_MAPPINGS=/tmp/fleet-root=/^repo'; do
  grep -Fxq "$setting" < <(printf '%s\n' "$root_out") || fail "$SCRIPT must map the checkout root ($setting)"
done
spaced_out="$(DEVELOPER_DIR=/nonexistent CMUX_FLEET_CAS_REPO_ROOT='/tmp/fleet root' CMUX_FLEET_CAS_ROOT=/nonexistent bash "$SCRIPT")"
if grep -Fq 'OTHER_PREFIX_MAPPINGS' < <(printf '%s\n' "$spaced_out"); then fail 'a root with whitespace must not be mapped'; fi
# A DerivedData outside the checkout maps too: its explicit modules and module
# cache are outside any project's intermediates.
dd_out="$(DEVELOPER_DIR=/nonexistent CMUX_FLEET_CAS_REPO_ROOT=/tmp/fleet-root CMUX_FLEET_CAS_DERIVED_DATA=/tmp/fleet-dd/ CMUX_FLEET_CAS_ROOT=/nonexistent bash "$SCRIPT")"
grep -Fxq 'SWIFT_OTHER_PREFIX_MAPPINGS=/tmp/fleet-root=/^repo /tmp/fleet-dd=/^dd' < <(printf '%s\n' "$dd_out") || fail "$SCRIPT must map CMUX_FLEET_CAS_DERIVED_DATA"
default_out="$(cd / && DEVELOPER_DIR=/nonexistent CMUX_FLEET_CAS_ROOT=/nonexistent bash "$SCRIPT")"
grep -Fxq "SWIFT_OTHER_PREFIX_MAPPINGS=$ROOT_DIR=/^repo" < <(printf '%s\n' "$default_out") || fail "$SCRIPT must map its own checkout root by default"

# Xcode 26.6 does not map the source roots back: the app's App Intents metadata step looked for
# "/^repo/cmux-next-ios/App/AgentChatIntents.swift" and failed the build (simulator step e853f624,
# 2026-12-16, on the one simulator host with Xcode 26.6 and no 27.2). The root maps were measured on
# 27.2 only: an Xcode before 27 keeps its source paths; 27 and later, and an unknown Xcode, map them.
fake_xcode() { # VERSION: a Developer dir whose version.plist says VERSION
  local app="$xcode_tmp/Xcode_$1.app/Contents"
  mkdir -p "$app/Developer"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n\t<key>CFBundleShortVersionString</key>\n\t<string>%s</string>\n</dict>\n</plist>\n' "$1" >"$app/version.plist"
  printf '%s\n' "$app/Developer"
}
xcode_tmp="$(mktemp -d)"
trap 'rm -rf "$xcode_tmp"' EXIT
old_out="$(DEVELOPER_DIR="$(fake_xcode 26.6)" CMUX_FLEET_CAS_REPO_ROOT=/tmp/fleet-root CMUX_FLEET_CAS_DERIVED_DATA=/tmp/fleet-dd CMUX_FLEET_CAS_ROOT=/nonexistent bash "$SCRIPT")"
if grep -Fq 'OTHER_PREFIX_MAPPINGS' < <(printf '%s\n' "$old_out"); then fail "$SCRIPT must not map the source roots for Xcode 26.6, got: $(grep -F OTHER_PREFIX_MAPPINGS <<<"$old_out" | head -n 1)"; fi
grep -Fxq 'SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES' < <(printf '%s\n' "$old_out") || fail "$SCRIPT must keep project mapping for Xcode 26.6"
new_out="$(DEVELOPER_DIR="$(fake_xcode 27.2)" CMUX_FLEET_CAS_REPO_ROOT=/tmp/fleet-root CMUX_FLEET_CAS_ROOT=/nonexistent bash "$SCRIPT")"
grep -Fxq 'SWIFT_OTHER_PREFIX_MAPPINGS=/tmp/fleet-root=/^repo' < <(printf '%s\n' "$new_out") || fail "$SCRIPT must map the checkout root for Xcode 27.2"

grep -Fq 'fleet-cas-settings.sh' "$SCRIPT" || fail 'compile script must query fleet-cas settings'
grep -Fq 'COMPILATION_CACHE_REMOTE_SERVICE_PATH' "$SCRIPT" || fail 'compile script must pass the fleet CAS socket setting'
grep -Fq 'fleet_plugin_ok' "$SCRIPT" || fail 'compile script must require a healthy fleet plugin response before switching CAS'
grep -Fq 'fleet_remote_ok' "$SCRIPT" || fail 'compile script must require a healthy fleet remote response before switching CAS'
grep -Fq 'fleet_cache_setting+=("COMPILATION_CACHE_CAS_PATH=$fleet_cas_root/cas")' "$SCRIPT" || fail 'healthy fleet routing must use the fixed Xcode CAS path'

grep -Fq 'glaeda-compile-telemetry.json' "$WORKFLOW" || fail 'compile admission must publish the host telemetry sidecar'

grep -Fq 'bash "$SCRIPT_DIR/fleet-compilation-cache.sh"' "$COMPILE" || fail 'admission must use the shared settings'
python3 "$ROOT_DIR/tests/test_ci_fleet_compilation_cache.py"
echo 'PASS: fleet compiler-cache settings and host telemetry are wired'
