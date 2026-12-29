#!/usr/bin/env bash
# Unit tests for scripts/measure/build-cache-env.sh and scripts/measure/nightly-dmg-cache.sh.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
measure_dir="$(cd "$here/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL measure-build-and-dmg-cache: $*" >&2; exit 1; }

# 1. measure_configure_build_caches configures persistent host caches, Cargo targets, and skips dsymutil.
(
  export HOME="$tmp/home"
  export CI_SHARED_CACHE_DIR="$tmp/shared"
  export CMUX_CI_STEP_CLASS="exclusive"
  unset CMUX_HOST_HELPER_CACHE_ROOT CMUX_OPTCHAT_CHIEF_CARGO_TARGET_DIR CMUX_MOBILE_HOST_CARGO_TARGET_DIR CMUX_RD_HOST_CARGO_TARGET_DIR CMUX_RELOAD_XCODEBUILD_SETTINGS
  mkdir -p "$HOME" "$CI_SHARED_CACHE_DIR"
  # shellcheck source=scripts/measure/build-cache-env.sh
  source "$measure_dir/build-cache-env.sh"
  measure_configure_build_caches unit-test
  [[ -n "${CMUX_HOST_HELPER_CACHE_ROOT:-}" && -d "$CMUX_HOST_HELPER_CACHE_ROOT" ]] || fail "CMUX_HOST_HELPER_CACHE_ROOT not configured"
  [[ "$CMUX_OPTCHAT_CHIEF_CARGO_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/optchat-chief" ]] || fail "unexpected chief cargo dir: $CMUX_OPTCHAT_CHIEF_CARGO_TARGET_DIR"
  [[ "$CMUX_MOBILE_HOST_CARGO_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/cmux-mobile-host" ]] || fail "unexpected mobile cargo dir: $CMUX_MOBILE_HOST_CARGO_TARGET_DIR"
  [[ "$CMUX_RD_HOST_CARGO_TARGET_DIR" == "$CI_SHARED_CACHE_DIR/measure-cargo/unit-test/cmux-rd-host" ]] || fail "unexpected rd cargo dir: $CMUX_RD_HOST_CARGO_TARGET_DIR"
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DEBUG_INFORMATION_FORMAT=dwarf"* ]] || fail "dsymutil skip missing"
)

# 2. measure_configure_build_caches respects explicit caller overrides.
(
  export HOME="$tmp/home"
  export CI_SHARED_CACHE_DIR="$tmp/shared"
  export CMUX_HOST_HELPER_CACHE_ROOT="$tmp/custom-host"
  export CMUX_OPTCHAT_CHIEF_CARGO_TARGET_DIR="$tmp/custom-chief"
  export CMUX_RELOAD_XCODEBUILD_SETTINGS="CUSTOM_FLAG=1"
  # shellcheck source=scripts/measure/build-cache-env.sh
  source "$measure_dir/build-cache-env.sh"
  measure_configure_build_caches unit-test
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$tmp/custom-host" ]] || fail "override CMUX_HOST_HELPER_CACHE_ROOT clobbered"
  [[ "$CMUX_OPTCHAT_CHIEF_CARGO_TARGET_DIR" == "$tmp/custom-chief" ]] || fail "override chief cargo dir clobbered"
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == "CUSTOM_FLAG=1" ]] || fail "override xcodebuild settings clobbered"
)

# 3. measure_download_nightly_dmg caches immutable nightly DMGs, hits cache on repeat, bounds to 2, and falls back for arbitrary URLs.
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
  u2="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1002.dmg"
  u3="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1003.dmg"
  u_other="https://example.com/other-app.dmg"

  # Miss -> populates cache and destination
  measure_download_nightly_dmg "$u1" "$tmp/dl/d1.dmg" test/1 "TEST" >/dev/null
  [[ "$(cat "$tmp/dl/d1.dmg")" == "payload:$u1" ]] || fail "d1 payload mismatch"
  [[ "$(wc -l < "$CURL_LOG")" -eq 1 ]] || fail "expected 1 curl call on miss"

  # Removing destination does not evict cache; second call is a cache hit (no curl)
  rm -f "$tmp/dl/d1.dmg"
  hit_out="$(measure_download_nightly_dmg "$u1" "$tmp/dl/d1b.dmg" test/1 "TEST")"
  [[ "$hit_out" == *"TEST dmg cache hit"* ]] || fail "expected cache hit log, got: $hit_out"
  [[ "$(cat "$tmp/dl/d1b.dmg")" == "payload:$u1" ]] || fail "d1b payload mismatch"
  [[ "$(wc -l < "$CURL_LOG")" -eq 1 ]] || fail "cache hit still invoked curl"

  # Adding 2 more nightly DMGs prunes cache to 2 entries
  sleep 1
  measure_download_nightly_dmg "$u2" "$tmp/dl/d2.dmg" test/1 "TEST" >/dev/null
  sleep 1
  measure_download_nightly_dmg "$u3" "$tmp/dl/d3.dmg" test/1 "TEST" >/dev/null
  cached_count="$(find "$CI_SHARED_CACHE_DIR/nightly-dmg-cache" -maxdepth 1 -name 'cmux-nightly-next-macos-arm64-*.dmg' | wc -l | tr -d ' ')"
  [[ "$cached_count" -eq 2 ]] || fail "expected 2 cached DMGs after pruning, got $cached_count"

  # Non-nightly URL falls back directly to curl without populating cache
  measure_download_nightly_dmg "$u_other" "$tmp/dl/other.dmg" test/1 "TEST" >/dev/null
  [[ "$(cat "$tmp/dl/other.dmg")" == "payload:$u_other" ]] || fail "other payload mismatch"
  [[ "$(wc -l < "$CURL_LOG")" -eq 4 ]] || fail "expected 4 total curl calls"
)

echo "measure-build-and-dmg-cache: ok"
