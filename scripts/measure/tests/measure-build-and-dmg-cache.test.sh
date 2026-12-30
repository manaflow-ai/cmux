#!/usr/bin/env bash
# Unit tests for scripts/measure/build-cache-env.sh and scripts/measure/nightly-dmg-cache.sh.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
measure_dir="$(cd "$here/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL measure-build-and-dmg-cache: $*" >&2; exit 1; }

# 1. measure_configure_build_caches sets persistent host cache, all 5 real Cargo target env vars, and skips dsymutil.
(
  export HOME="$tmp/home"
  export CMUX_MEASURE_ACCOUNT_HOME="$tmp/account"
  export CI_SHARED_CACHE_DIR="$tmp/shared"
  export CMUX_CI_STEP_CLASS="exclusive"
  unset CMUX_HOST_HELPER_CACHE_ROOT CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR CMUX_NEXT_MOBILE_HOST_TARGET_DIR \
    CMUX_NEXT_SCREEN_HELPER_TARGET_DIR CMUX_TUI_CLIENT_TARGET_DIR CMUX_NEXT_ACPMUX_TARGET_DIR \
    CMUX_RELOAD_XCODEBUILD_SETTINGS CMUX_RELOAD_COMPILATION_CACHE
  mkdir -p "$HOME" "$CMUX_MEASURE_ACCOUNT_HOME/Library/Caches" "$CI_SHARED_CACHE_DIR"
  # shellcheck source=scripts/measure/build-cache-env.sh
  source "$measure_dir/build-cache-env.sh"
  measure_configure_build_caches unit-test
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$tmp/account/Library/Caches/cmux-nightly-next/host-caches" ]] || fail "unexpected host cache: $CMUX_HOST_HELPER_CACHE_ROOT"
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/optchat-chief" ]] || fail "unexpected chief cargo dir: $CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR"
  [[ "$CMUX_NEXT_MOBILE_HOST_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/cmux-mobile-host" ]] || fail "unexpected mobile cargo dir: $CMUX_NEXT_MOBILE_HOST_TARGET_DIR"
  [[ "$CMUX_NEXT_SCREEN_HELPER_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/screen-sharing-helper" ]] || fail "unexpected screen cargo dir: $CMUX_NEXT_SCREEN_HELPER_TARGET_DIR"
  [[ "$CMUX_TUI_CLIENT_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/cmux-tui-client-target" ]] || fail "unexpected tui cargo dir: $CMUX_TUI_CLIENT_TARGET_DIR"
  [[ -z "${CMUX_RELOAD_COMPILATION_CACHE:-}" ]] || fail "expected CMUX_RELOAD_COMPILATION_CACHE unset (reload.sh auto)"
  [[ "$CMUX_NEXT_ACPMUX_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/acpmux" ]] || fail "unexpected acpmux cargo dir: $CMUX_NEXT_ACPMUX_TARGET_DIR"
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DEBUG_INFORMATION_FORMAT=dwarf"* ]] || fail "dsymutil skip missing"
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO"* ]] || fail "dsym accompany flag missing"
)

# 2. Respects caller overrides and appends dsymutil skip when other xcodebuild settings are set without DEBUG_INFORMATION_FORMAT.
(
  export HOME="$tmp/home"
  export CI_SHARED_CACHE_DIR="$tmp/shared"
  export CMUX_HOST_HELPER_CACHE_ROOT="$tmp/custom-host"
  export CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR="$tmp/custom-chief"
  export CMUX_RELOAD_XCODEBUILD_SETTINGS="CUSTOM_FLAG=1"
  export CMUX_RELOAD_COMPILATION_CACHE="0"
  # shellcheck source=scripts/measure/build-cache-env.sh
  source "$measure_dir/build-cache-env.sh"
  measure_configure_build_caches unit-test
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$tmp/custom-host" ]] || fail "override CMUX_HOST_HELPER_CACHE_ROOT clobbered"
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$tmp/custom-chief" ]] || fail "override chief cargo dir clobbered"
  [[ "$CMUX_RELOAD_COMPILATION_CACHE" == "0" ]] || fail "override CMUX_RELOAD_COMPILATION_CACHE clobbered"
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == "CUSTOM_FLAG=1 DEBUG_INFORMATION_FORMAT=dwarf DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO" ]] || fail "unexpected appended xcodebuild settings: $CMUX_RELOAD_XCODEBUILD_SETTINGS"
)
(
  export CMUX_RELOAD_XCODEBUILD_SETTINGS="DEBUG_INFORMATION_FORMAT=dwarf-with-dsym OTHER=1"
  # shellcheck source=scripts/measure/build-cache-env.sh
  source "$measure_dir/build-cache-env.sh"
  measure_configure_build_caches unit-test
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == "DEBUG_INFORMATION_FORMAT=dwarf-with-dsym OTHER=1" ]] || fail "explicit DEBUG_INFORMATION_FORMAT override clobbered"
)

# 3. measure_download_nightly_dmg caches immutable versioned DMGs (both nightly-next and NIGHTLY), hits on repeat, bounds to 2, falls back cleanly.
mkdir -p "$tmp/bin" "$tmp/dl"
cat > "$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "$CURL_LOG"
printf 'payload:%s\n' "$url" > "$out"
CURL
chmod +x "$tmp/bin/curl"

(
  export PATH="$tmp/bin:$PATH"
  export CI_SHARED_CACHE_DIR="$tmp/dmg-shared"
  export CURL_LOG="$tmp/curl.log"
  : > "$CURL_LOG"
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  source "$measure_dir/nightly-dmg-cache.sh"

  u1="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1001.dmg"
  u2="https://files-next.cmux.com/nightly-next/cmux-NIGHTLY-macos-arm64-1002.dmg"
  u3="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1003.dmg"
  u_other="https://example.com/other-app.dmg"

  measure_download_nightly_dmg "$u1" "$tmp/dl/d1.dmg" test/1 "TEST" >/dev/null
  [[ "$(cat "$tmp/dl/d1.dmg")" == "payload:$u1" ]] || fail "d1 payload mismatch"
  [[ "$(wc -l < "$CURL_LOG")" -eq 1 ]] || fail "expected 1 curl call on miss"

  rm -f "$tmp/dl/d1.dmg"
  hit_out="$(measure_download_nightly_dmg "$u1" "$tmp/dl/d1b.dmg" test/1 "TEST")"
  [[ "$hit_out" == *"TEST dmg cache hit"* ]] || fail "expected cache hit log, got: $hit_out"
  [[ "$(cat "$tmp/dl/d1b.dmg")" == "payload:$u1" ]] || fail "d1b payload mismatch"
  [[ "$(wc -l < "$CURL_LOG")" -eq 1 ]] || fail "cache hit still invoked curl"

  sleep 1
  measure_download_nightly_dmg "$u2" "$tmp/dl/d2.dmg" test/1 "TEST" >/dev/null
  sleep 1
  measure_download_nightly_dmg "$u3" "$tmp/dl/d3.dmg" test/1 "TEST" >/dev/null
  cached_count="$(find "$CI_SHARED_CACHE_DIR/nightly-dmg-cache" -maxdepth 1 -name '*.dmg' | wc -l | tr -d ' ')"
  [[ "$cached_count" -eq 2 ]] || fail "expected 2 cached DMGs after pruning, got $cached_count"

  measure_download_nightly_dmg "$u_other" "$tmp/dl/other.dmg" test/1 "TEST" >/dev/null
  [[ "$(cat "$tmp/dl/other.dmg")" == "payload:$u_other" ]] || fail "other payload mismatch"
  [[ "$(wc -l < "$CURL_LOG")" -eq 4 ]] || fail "expected 4 total curl calls"
)


# 4. measure_download_nightly_dmg falls back to CMUX_MEASURE_FLEET_CACHE_DIR when CI_SHARED_CACHE_DIR is unset.
(
  export PATH="$tmp/bin:$PATH"
  unset CI_SHARED_CACHE_DIR
  export CMUX_MEASURE_FLEET_CACHE_DIR="$tmp/fleet-cache"
  mkdir -p "$CMUX_MEASURE_FLEET_CACHE_DIR"
  export CURL_LOG="$tmp/curl-fleet.log"
  : > "$CURL_LOG"
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  source "$measure_dir/nightly-dmg-cache.sh"
  u="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-2001.dmg"
  measure_download_nightly_dmg "$u" "$tmp/dl/f1.dmg" test/1 "FLEET" >/dev/null
  hit="$(measure_download_nightly_dmg "$u" "$tmp/dl/f2.dmg" test/1 "FLEET")"
  [[ "$hit" == *"FLEET dmg cache hit"* ]] || fail "expected fleet cache fallback hit, got: $hit"
  [[ "$(wc -l < "$CURL_LOG")" -eq 1 ]] || fail "fleet cache fallback called curl twice"
)

# 5. measure_detach_dmg retries transient busy exits and falls back to -force on the final attempt.
cat > "$tmp/bin/hdiutil" <<'HDIUTIL'
#!/usr/bin/env bash
printf '%s
' "$*" >> "$HDIUTIL_LOG"
count="$(wc -l < "$HDIUTIL_LOG" | tr -d ' ')"
if [[ "$*" == *"-force"* ]]; then
  exit "${HDIUTIL_FORCE_RC:-0}"
fi
if [[ "$count" -lt "${HDIUTIL_SUCCEED_ON:-99}" ]]; then
  exit 16
fi
exit 0
HDIUTIL
chmod +x "$tmp/bin/hdiutil"

(
  export PATH="$tmp/bin:$PATH"
  export CMUX_MEASURE_DETACH_DELAYS="0 0"
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  source "$measure_dir/nightly-dmg-cache.sh"

  export HDIUTIL_LOG="$tmp/hdiutil-retry.log" HDIUTIL_SUCCEED_ON=2 HDIUTIL_FORCE_RC=0
  : > "$HDIUTIL_LOG"
  measure_detach_dmg "$tmp/mnt" || fail "expected retry success"
  [[ "$(wc -l < "$HDIUTIL_LOG")" -eq 2 ]] || fail "expected 2 hdiutil attempts on transient busy"

  export HDIUTIL_LOG="$tmp/hdiutil-force.log" HDIUTIL_SUCCEED_ON=99 HDIUTIL_FORCE_RC=0
  : > "$HDIUTIL_LOG"
  measure_detach_dmg "$tmp/mnt" || fail "expected -force fallback success"
  [[ "$(wc -l < "$HDIUTIL_LOG")" -eq 3 ]] || fail "expected 3 attempts (2 normal + 1 -force)"
  tail -n 1 "$HDIUTIL_LOG" | grep -q -- "-force" || fail "final attempt missing -force"
)

echo "measure-build-and-dmg-cache: ok"
