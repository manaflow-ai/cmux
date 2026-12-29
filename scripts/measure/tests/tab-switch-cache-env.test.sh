#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Source tab-switch.sh functions only (tab-switch.sh guards main behind BASH_SOURCE check).
# shellcheck source=scripts/measure/tab-switch.sh
source "$repo/scripts/measure/tab-switch.sh"

# 1. Host helper cache prefers account home, sets Cargo target dirs, and disables dsymutil.
(
  unset CMUX_HOST_HELPER_CACHE_ROOT CMUX_RELOAD_XCODEBUILD_SETTINGS CMUX_RELOAD_COMPILATION_CACHE \
    CARGO_PROFILE_RELEASE_LTO CARGO_PROFILE_RELEASE_CODEGEN_UNITS CMUX_CI_STEP_CLASS
  unset CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR CMUX_NEXT_MOBILE_HOST_TARGET_DIR
  unset CMUX_NEXT_SCREEN_HELPER_TARGET_DIR CMUX_TUI_CLIENT_TARGET_DIR
  export TSW_ACCOUNT_HOME="$tmp/account"
  export CI_SHARED_CACHE_DIR="$tmp/shared"
  tsw_configure_build_caches
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$tmp/account/Library/Caches/cmux-nightly-next/host-caches" ]]
  [[ "$CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" == "$tmp/shared/tab-switch-cargo/optchat-chief" ]]
  [[ "$CMUX_NEXT_MOBILE_HOST_TARGET_DIR" == "$tmp/shared/tab-switch-cargo/cmux-mobile-host" ]]
  [[ "$CMUX_TUI_CLIENT_TARGET_DIR" == "$tmp/shared/cmux-tui-client-target" ]]
  [[ "$CMUX_RELOAD_COMPILATION_CACHE" == "1" ]]
  [[ "$CARGO_PROFILE_RELEASE_LTO" == "thin" ]]
  [[ "$CARGO_PROFILE_RELEASE_CODEGEN_UNITS" == "16" ]]
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DEBUG_INFORMATION_FORMAT=dwarf"* ]]
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == *"DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO"* ]]
)

# 2. Fallback to CI_SHARED_CACHE_DIR when account home is empty, and honor caller overrides.
(
  unset CMUX_HOST_HELPER_CACHE_ROOT
  export TSW_ACCOUNT_HOME=""
  export CI_SHARED_CACHE_DIR="$tmp/shared2"
  export CMUX_RELOAD_XCODEBUILD_SETTINGS="DEBUG_INFORMATION_FORMAT=dwarf-with-dsym"
  tsw_configure_build_caches
  [[ "$CMUX_HOST_HELPER_CACHE_ROOT" == "$tmp/shared2/host-helper-caches" ]]
  [[ "$CMUX_RELOAD_XCODEBUILD_SETTINGS" == "DEBUG_INFORMATION_FORMAT=dwarf-with-dsym" ]]
)

# 3. Nightly DMG cache: caches immutable versioned DMGs, hits on second call without curl, caps to 2.
(
  fake_bin="$tmp/bin"
  mkdir -p "$fake_bin" "$tmp/shared3" "$tmp/out"
  curl_count="$tmp/curl-count"
  : > "$curl_count"
  cat > "$fake_bin/curl" <<EOF
#!/usr/bin/env bash
echo 1 >> "$curl_count"
out=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "-o" ]]; then out="\$2"; shift 2; else shift; fi
done
printf 'fake-dmg' > "\$out"
EOF
  chmod +x "$fake_bin/curl"
  export PATH="$fake_bin:$PATH"
  export CI_SHARED_CACHE_DIR="$tmp/shared3"

  tsw_download_nightly_dmg "https://files-next.cmux.com/nightly-next/cmux-NIGHTLY-macos-arm64-1001.dmg" "$tmp/out/a.dmg" TSW
  [[ "$(wc -l < "$curl_count" | tr -d ' ')" == "1" ]]
  tsw_download_nightly_dmg "https://files-next.cmux.com/nightly-next/cmux-NIGHTLY-macos-arm64-1001.dmg" "$tmp/out/b.dmg" TSW
  [[ "$(wc -l < "$curl_count" | tr -d ' ')" == "1" ]]
  tsw_download_nightly_dmg "https://files-next.cmux.com/nightly-next/cmux-NIGHTLY-macos-arm64-1002.dmg" "$tmp/out/c.dmg" TSW
  tsw_download_nightly_dmg "https://files-next.cmux.com/nightly-next/cmux-NIGHTLY-macos-arm64-1003.dmg" "$tmp/out/d.dmg" TSW
  cached_count="$(find "$tmp/shared3/nightly-dmg-cache" -maxdepth 1 -name '*.dmg' | wc -l | tr -d ' ')"
  [[ "$cached_count" == "2" ]]
)

echo "PASS: tab-switch cache env and nightly DMG cache"
