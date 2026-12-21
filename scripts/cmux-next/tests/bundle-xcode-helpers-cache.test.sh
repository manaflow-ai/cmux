#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/bundle-xcode-helpers-cache.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fixture="$tmp/repo"
mkdir -p \
  "$fixture/scripts/cmux-next" \
  "$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextCompat" \
  "$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextServerHelper" \
  "$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextServerHelperDaemon" \
  "$fixture/Packages/macOS/CmuxNext/ShareExtension" \
  "$tmp/bin"

cp "$repo_root/scripts/cmux-next/bundle-server-helper.sh" "$fixture/scripts/cmux-next/"
cp "$repo_root/scripts/cmux-next/bundle-share-extension.sh" "$fixture/scripts/cmux-next/"
cp "$repo_root/scripts/cmux-next/share-extension.entitlements" "$fixture/scripts/cmux-next/"
chmod +x "$fixture/scripts/cmux-next/bundle-server-helper.sh" "$fixture/scripts/cmux-next/bundle-share-extension.sh"

printf 'public struct Mutex {}
' >"$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextCompat/Mutex.swift"
printf 'public func helperEntry() {}
' >"$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextServerHelper/Helper.swift"
printf 'helperEntry()
' >"$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextServerHelperDaemon/main.swift"
printf 'public class CmuxShareViewController {}
' >"$fixture/Packages/macOS/CmuxNext/ShareExtension/ShareViewController.swift"

log="$tmp/calls.log"
: >"$log"

cat >"$fixture/scripts/codesign-retry.sh" <<'EOF'
#!/usr/bin/env bash
echo "codesign-retry $*" >>"$TEST_LOG"
EOF
chmod +x "$fixture/scripts/codesign-retry.sh"

cat >"$tmp/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Handle version queries without logging them as compiles.
for a in "$@"; do
  if [[ "$a" == "--version" ]]; then
    echo "Apple Swift version 6.1"
    exit 0
  fi
  if [[ "$a" == "--show-sdk-version" ]]; then
    echo "15.4"
    exit 0
  fi
done
if [[ "${1:-}" == "--sdk" ]]; then
  shift 2
fi
tool="${1:?}"
shift
echo "$tool $*" >>"$TEST_LOG"
out=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" || "$prev" == "-output" || "$prev" == "-emit-module-path" ]]; then
    mkdir -p "$(dirname "$arg")"
    printf 'fake-%s
' "$tool" >"$arg"
  fi
  prev="$arg"
done
EOF

cat >"$tmp/bin/lipo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "lipo $*" >>"$TEST_LOG"
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-output" ]]; then
    mkdir -p "$(dirname "$arg")"
    printf 'fake-lipo
' >"$arg"
  fi
  prev="$arg"
done
EOF

cat >"$tmp/bin/codesign" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "codesign $*" >>"$TEST_LOG"
EOF

cat >"$tmp/bin/plutil" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-create" ]]; then
  printf '<plist/>
' >"${3:?}"
fi
exit 0
EOF

chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
export TEST_LOG="$log"

assert_count() {
  local pattern="$1" want="$2" label="$3"
  local got
  got="$(grep -c "^$pattern " "$log" || true)"
  if [[ "$got" -ne "$want" ]]; then
    echo "FAIL [$label]: expected $want '$pattern' calls, got $got" >&2
    cat "$log" >&2
    exit 1
  fi
}

# ---- Test 1: bundle-server-helper.sh ----
sh_build="$tmp/sh-build"
sh_temp="$tmp/sh-temp"
mkdir -p "$sh_build/cmux.app/Contents/MacOS" "$sh_temp"

run_sh() {
  : >"$log"
  env PATH="$tmp/bin:/usr/bin:/bin" HOME="$tmp" \
    TARGET_BUILD_DIR="$sh_build" WRAPPER_NAME="cmux.app" TARGET_TEMP_DIR="$sh_temp" \
    SRCROOT="$fixture" ARCHS=arm64 CONFIGURATION="${TEST_CFG:-Debug}" \
    CODE_SIGNING_ALLOWED=YES EXPANDED_CODE_SIGN_IDENTITY="${TEST_SIGN_ID:-AppleDev}" \
    PRODUCT_BUNDLE_IDENTIFIER="${TEST_BUNDLE_ID:-com.cmuxterm.app.debug}" \
    bash "$fixture/scripts/cmux-next/bundle-server-helper.sh" >/dev/null
}

# 1a. Cold build runs 3 swiftc calls + 1 codesign.
run_sh
assert_count swiftc 3 "server-helper cold"
assert_count codesign 1 "server-helper cold"
[[ -x "$sh_build/cmux.app/Contents/Resources/libexec/cmux-server-helper" ]]

# 1b. Warm unchanged rebuild skips ALL swiftc and codesign calls.
run_sh
assert_count swiftc 0 "server-helper warm"
assert_count codesign 0 "server-helper warm"

# 1c. Changing signing identity skips swiftc (reuses binary) and runs codesign.
TEST_SIGN_ID="DeveloperID" run_sh
assert_count swiftc 0 "server-helper sign change"
assert_count codesign 1 "server-helper sign change"

# 1d. Removing bundled binary re-stages + re-signs without recompiling swiftc.
rm -f "$sh_build/cmux.app/Contents/Resources/libexec/cmux-server-helper"
TEST_SIGN_ID="DeveloperID" run_sh
assert_count swiftc 0 "server-helper missing output"
assert_count codesign 1 "server-helper missing output"

# 1e. Editing a Swift source file invalidates binary cache and recompiles + re-signs.
printf '// edit
' >>"$fixture/Packages/macOS/CmuxNext/Sources/CmuxNextServerHelper/Helper.swift"
TEST_SIGN_ID="DeveloperID" run_sh
assert_count swiftc 3 "server-helper source edit"
assert_count codesign 1 "server-helper source edit"

# 1f. Switching Debug -> Release invalidates binary cache and recompiles + re-signs.
TEST_CFG="Release" TEST_SIGN_ID="DeveloperID" run_sh
assert_count swiftc 3 "server-helper config change"
assert_count codesign 1 "server-helper config change"

# ---- Test 2: bundle-share-extension.sh ----
se_build="$tmp/se-build"
se_temp="$tmp/se-temp"
mkdir -p "$se_build/cmux.app/Contents/Resources" "$se_temp"

run_se() {
  : >"$log"
  env PATH="$tmp/bin:/usr/bin:/bin" HOME="$tmp" \
    TARGET_BUILD_DIR="$se_build" UNLOCALIZED_RESOURCES_FOLDER_PATH="cmux.app/Contents/Resources" \
    TARGET_TEMP_DIR="$se_temp" SRCROOT="$fixture" ARCHS=arm64 \
    PRODUCT_BUNDLE_IDENTIFIER="${SE_BUNDLE_ID:-com.cmuxterm.app.debug}" \
    PRODUCT_NAME="${SE_NAME:-cmux}" CURRENT_PROJECT_VERSION="1" MARKETING_VERSION="1.0" \
    EXPANDED_CODE_SIGN_IDENTITY="${SE_SIGN_ID:-AppleDev}" CMUX_TIMESTAMP=none \
    bash "$fixture/scripts/cmux-next/bundle-share-extension.sh" >/dev/null
}

# 2a. Cold build runs swiftc + lipo + codesign-retry and writes phase stamp.
run_se
assert_count swiftc 1 "share-ext cold"
assert_count lipo 1 "share-ext cold"
assert_count codesign-retry 1 "share-ext cold"
[[ -f "$se_temp/bundle-share-extension.stamp" ]]
[[ -x "$se_build/cmux.app/Contents/PlugIns/CmuxShare.appex/Contents/MacOS/CmuxShare" ]]

# 2b. Warm unchanged rebuild skips swiftc, lipo, and codesign-retry while still writing phase stamp.
run_se
assert_count swiftc 0 "share-ext warm"
assert_count lipo 0 "share-ext warm"
assert_count codesign-retry 0 "share-ext warm"
[[ -f "$se_temp/bundle-share-extension.stamp" ]]

# 2c. Changing bundle id reuses compiled binary (0 swiftc) and re-signs updated Info.plist (1 codesign-retry).
SE_BUNDLE_ID="com.cmuxterm.app.nightly" run_se
assert_count swiftc 0 "share-ext bundle id change"
assert_count codesign-retry 1 "share-ext bundle id change"
grep -q "com.cmuxterm.app.nightly.share" "$se_build/cmux.app/Contents/PlugIns/CmuxShare.appex/Contents/Info.plist"

# 2d. Removing appex re-bundles and re-signs without recompiling swiftc.
rm -rf "$se_build/cmux.app/Contents/PlugIns/CmuxShare.appex"
SE_BUNDLE_ID="com.cmuxterm.app.nightly" run_se
assert_count swiftc 0 "share-ext missing appex"
assert_count codesign-retry 1 "share-ext missing appex"

# 2e. Editing ShareViewController.swift recompiles, lipos, and re-signs.
printf '// edit
' >>"$fixture/Packages/macOS/CmuxNext/ShareExtension/ShareViewController.swift"
SE_BUNDLE_ID="com.cmuxterm.app.nightly" run_se
assert_count swiftc 1 "share-ext source edit"
assert_count lipo 1 "share-ext source edit"
assert_count codesign-retry 1 "share-ext source edit"

echo "PASS: bundle-xcode-helpers-cache.test.sh"
