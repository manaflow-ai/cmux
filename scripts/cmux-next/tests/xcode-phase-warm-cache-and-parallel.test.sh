#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Hermetic tests for Xcode phase warm-cache and universal parallel builds:
#   1. embed-remote-browser-host.sh: warm-hit skips rebuild/codesign and rewrites
#      the Xcode output stamp; failure leaves no stale stamp; CMUX_TIMESTAMP
#      change invalidates non-adhoc stamp.
#   2. embed-cef.sh: universal builds run arm64 + x86_64 ensure-cef.sh and
#      build-cef-shim.sh concurrently (2-way rendezvous barriers), lipo in
#      deterministic arm64 x86_64 order, and fail closed on single-arch errors.
#   3. bundle-mediaremote-adapter.sh: universal builds run arm64 + x86_64
#      xcrun clang compiles concurrently (2-way rendezvous barrier), lipo in
#      deterministic arm64 x86_64 order, reuse on warm reruns, and fail closed.
#   4. bundle-cli-resources.sh: warm rerun preserves mtimes of unchanged
#      Resources/bin files, helper shims, and toolchain-licenses while pruning
#      obsolete owned helpers and updating edited files.
# Runs on Linux and macOS without network or real signing identities.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

mtime_of() {
  python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"
}

# =============================================================================
# 1. embed-remote-browser-host.sh: warm reuse + fail-closed stamp + ts invalidation
# =============================================================================
rbh_dir="$TMP/rbh"
mkdir -p "$rbh_dir/scripts" "$rbh_dir/bin" "$rbh_dir/build/app.app/Contents/Frameworks/Chromium Embedded Framework.framework" "$rbh_dir/tmp"
cp "$ROOT/scripts/cmux-next/embed-remote-browser-host.sh" "$ROOT/scripts/cmux-next/remote-browser-host-layout.sh" "$rbh_dir/scripts/"
cp "$ROOT/scripts/codesign-parallel.sh" "$rbh_dir/"
printf '#!/usr/bin/env bash\nexec codesign "$@"\n' > "$rbh_dir/codesign-retry.sh"
chmod +x "$rbh_dir/codesign-retry.sh"

printf '#!/bin/sh\necho host\n' > "$rbh_dir/host-bin"
printf '#!/bin/sh\necho helper\n' > "$rbh_dir/helper-bin"
chmod +x "$rbh_dir/host-bin" "$rbh_dir/helper-bin"
host_sha="$(sha256_file "$rbh_dir/host-bin")"
cef_sha="1111111111111111111111111111111111111111111111111111111111111111"
printf '{"asset":"host","arch":"arm64","sha256":"%s","cef_sha256":"%s"}\n' "$host_sha" "$cef_sha" > "$rbh_dir/pin.json"
printf '{"sha256":"%s"}\n' "$cef_sha" > "$rbh_dir/cef-manifest.json"
printf '#!/usr/bin/env bash\necho "%s"\n' "$rbh_dir/host-bin" > "$rbh_dir/scripts/ensure-remote-browser-host.sh"
chmod +x "$rbh_dir/scripts/ensure-remote-browser-host.sh"

cat > "$rbh_dir/bin/lipo" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == -archs ]]; then echo arm64; exit 0; fi
exit 1
SH
cat > "$rbh_dir/bin/codesign" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == --verify ]]; then
  [[ -e "${2:?}" ]]
  exit $?
fi
printf '%s\n' "$*" >> "${CODESIGN_LOG:?}"
SH
chmod +x "$rbh_dir/bin/lipo" "$rbh_dir/bin/codesign"

run_rbh() {
  local extra_env=("$@")
  env -i PATH="$rbh_dir/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
    ARCHS=arm64 CONFIGURATION=Debug \
    TARGET_BUILD_DIR="$rbh_dir/build" TARGET_TEMP_DIR="$rbh_dir/tmp" WRAPPER_NAME=app.app \
    CMUX_NEXT_RB_HOST_PIN="$rbh_dir/pin.json" CMUX_CEF_MANIFEST="$rbh_dir/cef-manifest.json" \
    CMUX_NEXT_RB_HOST_HELPER="$rbh_dir/helper-bin" \
    CODESIGN_LOG="$rbh_dir/codesign.log" \
    ${extra_env[@]+"${extra_env[@]}"} \
    bash "$rbh_dir/scripts/embed-remote-browser-host.sh"
}

out1="$(run_rbh 2>&1)" || fail "rbh run 1 failed" "$out1"
[[ -f "$rbh_dir/tmp/embed-remote-browser-host.stamp" ]] || fail "rbh run 1 wrote no stamp" "$out1"
signs1="$(wc -l < "$rbh_dir/codesign.log" | tr -d ' ')"
(( signs1 >= 6 )) || fail "rbh run 1 expected >=6 codesign calls, got $signs1"
rbh_exe="$rbh_dir/build/app.app/Contents/Helpers/cmux-remote-browser-host.app/Contents/MacOS/cmux-remote-browser-host"
touch -t 202001010000 "$rbh_exe"
m_before="$(mtime_of "$rbh_exe")"

out2="$(run_rbh 2>&1)" || fail "rbh run 2 (warm) failed" "$out2"
grep -q "already embedded" < <(printf '%s\n' "$out2") || fail "rbh warm run did not reuse embed" "$out2"
[[ -f "$rbh_dir/tmp/embed-remote-browser-host.stamp" ]] || fail "rbh warm run lost output stamp"
signs2="$(wc -l < "$rbh_dir/codesign.log" | tr -d ' ')"
[[ "$signs1" == "$signs2" ]] || fail "rbh warm run invoked codesign ($signs1 -> $signs2)"
[[ "$(mtime_of "$rbh_exe")" == "$m_before" ]] || fail "rbh warm run rewrote host binary"

# Non-adhoc identity with changing CMUX_TIMESTAMP invalidates stamp.
out3="$(run_rbh EXPANDED_CODE_SIGN_IDENTITY="Developer ID" CMUX_TIMESTAMP=none 2>&1)" || fail "rbh run 3 failed" "$out3"
signs3="$(wc -l < "$rbh_dir/codesign.log" | tr -d ' ')"
(( signs3 > signs2 )) || fail "rbh identity change did not re-sign"
out4="$(run_rbh EXPANDED_CODE_SIGN_IDENTITY="Developer ID" CMUX_TIMESTAMP= 2>&1)" || fail "rbh run 4 failed" "$out4"
signs4="$(wc -l < "$rbh_dir/codesign.log" | tr -d ' ')"
(( signs4 > signs3 )) || fail "rbh CMUX_TIMESTAMP change did not invalidate stamp"

# Deleting one of the 5 helper apps forces a rebuild instead of a false warm hit.
rm -rf "$rbh_dir/build/app.app/Contents/Helpers/cmux-remote-browser-host.app/Contents/Frameworks/cmux-remote-browser-host Helper (GPU).app"
out4b="$(run_rbh EXPANDED_CODE_SIGN_IDENTITY="Developer ID" CMUX_TIMESTAMP= 2>&1)" || fail "rbh run 4b failed" "$out4b"
signs4b="$(wc -l < "$rbh_dir/codesign.log" | tr -d ' ')"
(( signs4b > signs4 )) || fail "rbh missing helper did not trigger rebuild"

# CMUX_CEF_PATH set without a CEF manifest must succeed cleanly (trailing empty JSON line).
out_local_cef="$(run_rbh CMUX_CEF_PATH="$rbh_dir/local-cef" CMUX_CEF_MANIFEST="$rbh_dir/missing-manifest.json" 2>&1)" \
  || fail "rbh with CMUX_CEF_PATH and missing manifest failed" "$out_local_cef"
grep -q "CMUX_CEF_PATH is set" < <(printf '%s\n' "$out_local_cef") || fail "rbh did not hit CMUX_CEF_PATH branch" "$out_local_cef"

# Failing run must NOT leave a stale output stamp.
printf '{"sha256":"2222222222222222222222222222222222222222222222222222222222222222"}\n' > "$rbh_dir/cef-manifest.json"
if run_rbh >/dev/null 2>&1; then
  fail "rbh pin mismatch unexpectedly succeeded"
fi
[[ ! -e "$rbh_dir/tmp/embed-remote-browser-host.stamp" ]] || fail "rbh failed run left stale stamp behind"

# =============================================================================
# 2. embed-cef.sh: parallel universal ensure-cef + build-cef-shim + deterministic lipo
# =============================================================================
cef_dir="$TMP/cef"
mkdir -p "$cef_dir/scripts" "$cef_dir/bin" "$cef_dir/cache" "$cef_dir/build/app.app/Contents/Frameworks" "$cef_dir/tmp"
cp "$ROOT/scripts/cmux-next/embed-cef.sh" "$ROOT/scripts/cmux-next/cef-locale-allowlist.sh" \
   "$ROOT/scripts/cmux-next/cef-pak-drop.py" "$cef_dir/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$cef_dir/scripts/bundle-ublock.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$cef_dir/scripts/install-cef-credits.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$cef_dir/scripts/install-cef-license.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$cef_dir/scripts/sign-cef.sh"
printf '#!/usr/bin/env bash\necho "%s"\n' "$cef_dir/cache" > "$cef_dir/scripts/cef-cache-root.sh"
printf '{"chromium":"1.0"}\n' > "$cef_dir/scripts/cef-manifest.json"

for a in arm64 x86_64; do
  d="$cef_dir/dist/146.0"
  [[ "$a" == x86_64 ]] && d="$cef_dir/dist/146.0-x86_64"
  mkdir -p "$d/Chromium Embedded Framework.framework/Libraries" "$d/Chromium Embedded Framework.framework/Resources"
  : > "$d/Chromium Embedded Framework.framework/Chromium Embedded Framework"
done
mkdir -p "$cef_dir/dist/146.0-universal/Chromium Embedded Framework.framework/Libraries" \
         "$cef_dir/dist/146.0-universal/Chromium Embedded Framework.framework/Resources"
: > "$cef_dir/dist/146.0-universal/Chromium Embedded Framework.framework/Chromium Embedded Framework"

cat > "$cef_dir/scripts/ensure-cef.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
arch="arm64"
while [[ $# -gt 0 ]]; do
  if [[ "$1" == --arch ]]; then arch="$2"; shift 2; continue; fi
  shift
done
if [[ -n "${ENSURE_BARRIER:-}" ]]; then
  : > "$ENSURE_BARRIER/$arch"
  other="x86_64"; [[ "$arch" == x86_64 ]] && other="arm64"
  waited=0
  while [[ ! -f "$ENSURE_BARRIER/$other" ]]; do
    (( waited < 80 )) || { echo "ensure-cef: $other never started concurrently with $arch" >&2; exit 9; }
    sleep 0.05; waited=$((waited + 1))
  done
fi
if [[ "$arch" == arm64 ]]; then
  echo "${CEF_DIST_ROOT:?}/146.0"
else
  echo "${CEF_DIST_ROOT:?}/146.0-x86_64"
fi
SH
cat > "$cef_dir/scripts/merge-cef-universal.sh" <<'SH'
#!/usr/bin/env bash
echo "${CEF_DIST_ROOT:?}/146.0-universal"
SH
cat > "$cef_dir/scripts/build-cef-shim.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
arch="${CMUX_CEF_ARCH:?}"
if [[ -n "${FAIL_SHIM_ARCH:-}" && "$arch" == "$FAIL_SHIM_ARCH" ]]; then
  echo "forced shim failure for $arch" >&2
  exit 13
fi
if [[ -n "${SHIM_BARRIER:-}" ]]; then
  : > "$SHIM_BARRIER/$arch"
  other="x86_64"; [[ "$arch" == x86_64 ]] && other="arm64"
  waited=0
  while [[ ! -f "$SHIM_BARRIER/$other" ]]; do
    (( waited < 80 )) || { echo "build-cef-shim: $other never started concurrently with $arch" >&2; exit 9; }
    sleep 0.05; waited=$((waited + 1))
  done
fi
out="$2/stub-$arch"
mkdir -p "$out"
for b in libcmux_cef_shim.dylib cmux-cef-helper cmux-chromium-host; do
  printf '%s:%s\n' "$arch" "$b" > "$out/$b"
done
chmod +x "$out/cmux-cef-helper" "$out/cmux-chromium-host"
printf 'key-%s' "$arch" > "$out/.build-key"
echo "$out"
SH
chmod +x "$cef_dir/scripts/"*.sh

cat > "$cef_dir/bin/lipo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == -create ]]; then
  shift
  a="$1"; b="$2"; out="$4"
  printf '%s+%s\n' "$(cat "$a")" "$(cat "$b")" > "$out"
  exit 0
fi
exit 1
SH
printf '#!/usr/bin/env bash\nmkdir -p "$(dirname "$2")"; cp -R "$1" "$2"\n' > "$cef_dir/bin/ditto"
printf '#!/usr/bin/env bash\nexit 0\n' > "$cef_dir/bin/codesign"
chmod +x "$cef_dir/bin/"*

mkdir -p "$cef_dir/eb" "$cef_dir/sb"
out_cef="$(env -i PATH="$cef_dir/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  ARCHS="arm64 x86_64" PRODUCT_NAME="cmux DEV" PRODUCT_BUNDLE_IDENTIFIER="com.cmuxterm.app.debug" \
  TARGET_BUILD_DIR="$cef_dir/build" TARGET_TEMP_DIR="$cef_dir/tmp" DERIVED_FILE_DIR="$cef_dir/tmp" \
  WRAPPER_NAME=app.app CMUX_CEF_EMBED_CACHE=0 \
  CEF_DIST_ROOT="$cef_dir/dist" ENSURE_BARRIER="$cef_dir/eb" SHIM_BARRIER="$cef_dir/sb" \
  bash "$cef_dir/scripts/embed-cef.sh" 2>&1)" || fail "universal embed-cef parallel run failed" "$out_cef"
[[ -f "$cef_dir/tmp/embed-cef.stamp" ]] || fail "embed-cef wrote no phase stamp" "$out_cef"
grep -Fx "arm64:libcmux_cef_shim.dylib+x86_64:libcmux_cef_shim.dylib" "$cef_dir/build/app.app/Contents/Frameworks/libcmux_cef_shim.dylib" >/dev/null \
  || fail "universal shim lipo order was not arm64 then x86_64" "$(cat "$cef_dir/build/app.app/Contents/Frameworks/libcmux_cef_shim.dylib")"

# Fail closed when one arch shim build fails.
if env -i PATH="$cef_dir/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  ARCHS="arm64 x86_64" PRODUCT_NAME="cmux DEV" PRODUCT_BUNDLE_IDENTIFIER="com.cmuxterm.app.debug" \
  TARGET_BUILD_DIR="$cef_dir/build" TARGET_TEMP_DIR="$cef_dir/tmp" DERIVED_FILE_DIR="$cef_dir/tmp" \
  WRAPPER_NAME=app.app CMUX_CEF_EMBED_CACHE=0 \
  CEF_DIST_ROOT="$cef_dir/dist" FAIL_SHIM_ARCH=x86_64 \
  bash "$cef_dir/scripts/embed-cef.sh" >/dev/null 2>&1; then
  fail "embed-cef unexpectedly succeeded when x86_64 shim failed"
fi
[[ ! -e "$cef_dir/tmp/embed-cef.stamp" ]] || fail "embed-cef left phase stamp after failure"

# =============================================================================
# 3. bundle-mediaremote-adapter.sh: parallel universal clang + warm hit + fail closed
# =============================================================================
mr_dir="$TMP/mr"
mkdir -p "$mr_dir/repo/vendor/mediaremote-adapter/bin" "$mr_dir/repo/vendor/mediaremote-adapter/src/adapter" \
         "$mr_dir/bin" "$mr_dir/build/app.app" "$mr_dir/tmp"
printf '#!/usr/bin/perl\n' > "$mr_dir/repo/vendor/mediaremote-adapter/bin/mediaremote-adapter.pl"
printf 'BSD\n' > "$mr_dir/repo/vendor/mediaremote-adapter/LICENSE"
printf 'int x;\n' > "$mr_dir/repo/vendor/mediaremote-adapter/src/adapter/env.m"

cat > "$mr_dir/bin/xcrun" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
tool="$1"; shift
printf '%s %s\n' "$tool" "$*" >> "${XCRUN_LOG:?}"
if [[ "$tool" == clang ]]; then
  arch=""; out=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -arch) arch="$2"; shift 2; continue ;;
      -o) out="$2"; shift 2; continue ;;
    esac
    shift
  done
  if [[ -n "${FAIL_CLANG_ARCH:-}" && "$arch" == "$FAIL_CLANG_ARCH" ]]; then
    echo "forced clang fail for $arch" >&2
    exit 11
  fi
  if [[ -n "${CLANG_BARRIER:-}" ]]; then
    : > "$CLANG_BARRIER/$arch"
    other="x86_64"; [[ "$arch" == x86_64 ]] && other="arm64"
    waited=0
    while [[ ! -f "$CLANG_BARRIER/$other" ]]; do
      (( waited < 80 )) || { echo "clang: $other never started concurrently with $arch" >&2; exit 9; }
      sleep 0.05; waited=$((waited + 1))
    done
  fi
  printf 'slice:%s\n' "$arch" > "$out"
  exit 0
fi
if [[ "$tool" == lipo ]]; then
  shift # -create
  slices=(); out=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == -output ]]; then out="$2"; shift 2; continue; fi
    slices+=("$(cat "$1")"); shift
  done
  printf '%s\n' "${slices[*]}" > "$out"
  exit 0
fi
exit 1
SH
chmod +x "$mr_dir/bin/xcrun"
mkdir -p "$mr_dir/cb"
mr_script="$mr_dir/bundle-mediaremote-adapter.sh"
cp "$ROOT/scripts/cmux-next/bundle-mediaremote-adapter.sh" "$mr_script"
if [[ ! -x /usr/bin/codesign ]]; then
  printf '#!/usr/bin/env bash\nexit 0\n' > "$mr_dir/bin/codesign"
  chmod +x "$mr_dir/bin/codesign"
  sed "s|/usr/bin/codesign|codesign|g" "$ROOT/scripts/cmux-next/bundle-mediaremote-adapter.sh" > "$mr_script"
  chmod +x "$mr_script"
fi

out_mr1="$(env -i PATH="$mr_dir/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  SRCROOT="$mr_dir/repo" TARGET_BUILD_DIR="$mr_dir/build" TARGET_TEMP_DIR="$mr_dir/tmp" \
  WRAPPER_NAME=app.app ARCHS="arm64 x86_64" \
  XCRUN_LOG="$mr_dir/xcrun.log" CLANG_BARRIER="$mr_dir/cb" \
  bash "$mr_script" 2>&1)" || fail "universal mediaremote parallel compile failed" "$out_mr1"
grep -Fx "slice:arm64 slice:x86_64" "$mr_dir/build/app.app/Contents/Frameworks/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter" >/dev/null \
  || fail "mediaremote lipo order wrong"

calls_before="$(wc -l < "$mr_dir/xcrun.log" | tr -d ' ')"
out_mr2="$(env -i PATH="$mr_dir/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  SRCROOT="$mr_dir/repo" TARGET_BUILD_DIR="$mr_dir/build" TARGET_TEMP_DIR="$mr_dir/tmp" \
  WRAPPER_NAME=app.app ARCHS="arm64 x86_64" \
  XCRUN_LOG="$mr_dir/xcrun.log" \
  bash "$mr_script" 2>&1)" || fail "mediaremote warm run failed" "$out_mr2"
grep -q "unchanged" < <(printf '%s\n' "$out_mr2") || fail "mediaremote warm run did not skip" "$out_mr2"
[[ "$(wc -l < "$mr_dir/xcrun.log" | tr -d ' ')" == "$calls_before" ]] || fail "mediaremote warm run called xcrun"

rm -f "$mr_dir/tmp/mediaremote-adapter/stamp"
if env -i PATH="$mr_dir/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  SRCROOT="$mr_dir/repo" TARGET_BUILD_DIR="$mr_dir/build" TARGET_TEMP_DIR="$mr_dir/tmp" \
  WRAPPER_NAME=app.app ARCHS="arm64 x86_64" \
  XCRUN_LOG="$mr_dir/xcrun.log" FAIL_CLANG_ARCH=x86_64 \
  bash "$mr_script" >/dev/null 2>&1; then
  fail "mediaremote unexpectedly succeeded on clang failure"
fi
[[ ! -e "$mr_dir/tmp/mediaremote-adapter/stamp" ]] || fail "mediaremote left stamp after failure"

# =============================================================================
# 4. bundle-cli-resources.sh: mtime preservation + stale owned-bin pruning
# =============================================================================
cli_dir="$TMP/cli"
mkdir -p "$cli_dir/repo/Resources/bin" \
         "$cli_dir/repo/scripts/cmux-next/url-open" \
         "$cli_dir/repo/scripts/lib" \
         "$cli_dir/repo/cmux-tui/spec" \
         "$cli_dir/repo/backend/catalog" \
         "$cli_dir/repo/cmux-tui/bindings/typescript/src" \
         "$cli_dir/repo/cmux-tui/bindings/typescript/code-mode" \
         "$cli_dir/repo/cmux-tui/build-support/notices/toolchains/texts/zig-0.16.0" \
         "$cli_dir/build/app.app/Contents/Resources" "$cli_dir/tmp"

cp "$ROOT/scripts/cmux-next/compact-json.py" "$ROOT/scripts/cmux-next/pack-code-mode.py" "$cli_dir/repo/scripts/cmux-next/"
cp "$ROOT/cmux-tui/build-support/notices/toolchains/toolchain_notices.py" "$cli_dir/repo/cmux-tui/build-support/notices/toolchains/"
printf 'MIT\n' > "$cli_dir/repo/cmux-tui/build-support/notices/toolchains/texts/zig-0.16.0/LICENSE"
zig_sha="$(sha256_file "$cli_dir/repo/cmux-tui/build-support/notices/toolchains/texts/zig-0.16.0/LICENSE")"
cat > "$cli_dir/repo/cmux-tui/build-support/notices/toolchains/toolchains.json" <<JSON
{
  "bundle_dir": "Contents/Resources/toolchain-licenses",
  "rust": [],
  "zig": [
    {"version": "0.16.0", "ci_version": "0.16.0", "file": "zig-0.16.0/LICENSE", "sha256": "$zig_sha", "source": "test", "ghostty_sources": [], "binaries": "cmux"}
  ]
}
JSON
printf '#!/bin/sh\necho prof\n' > "$cli_dir/repo/Resources/bin/start-cmux-profiling"
chmod +x "$cli_dir/repo/Resources/bin/start-cmux-profiling"
for f in cmux-code-mode-runner cmux-code-mode-sandbox cmux-code-mode-unpack cmux-code-mode-macos-profile; do
  printf '#!/bin/sh\necho %s\n' "$f" > "$cli_dir/repo/scripts/cmux-next/$f"
done
printf '#!/bin/sh\necho shim\n' > "$cli_dir/repo/scripts/lib/cmux-dev-shim-install"
for f in cmux-open-url open xdg-open; do
  printf '#!/bin/sh\necho %s\n' "$f" > "$cli_dir/repo/scripts/cmux-next/url-open/$f"
done
printf '{"ops":[]}\n' > "$cli_dir/repo/cmux-tui/spec/resource-operations-v2.json"
printf '{"ops":[]}\n' > "$cli_dir/repo/backend/catalog/cloud-operations.json"
printf '{"ops":[]}\n' > "$cli_dir/repo/backend/catalog/cloud-relay-operations.json"
printf 'export const x = 1;\n' > "$cli_dir/repo/cmux-tui/bindings/typescript/src/index.ts"
printf 'export const m = 1;\n' > "$cli_dir/repo/cmux-tui/bindings/typescript/code-mode/mcp.mjs"
printf 'export const p = 1;\n' > "$cli_dir/repo/cmux-tui/bindings/typescript/code-mode/proxy.mjs"

run_cli() {
  SRCROOT="$cli_dir/repo" \
  TARGET_BUILD_DIR="$cli_dir/build" \
  TARGET_TEMP_DIR="$cli_dir/tmp" \
  UNLOCALIZED_RESOURCES_FOLDER_PATH="app.app/Contents/Resources" \
  bash "$ROOT/scripts/cmux-next/bundle-cli-resources.sh"
}

run_cli >/dev/null || fail "bundle-cli-resources run 1 failed"
bin_out="$cli_dir/build/app.app/Contents/Resources/bin"
res_out="$cli_dir/build/app.app/Contents/Resources"
touch -t 202001010000 "$bin_out/start-cmux-profiling" "$bin_out/cmux-open-url" "$res_out/code-mode.tar.xz" "$res_out/toolchain-licenses/zig-0.16.0/LICENSE"
m_prof="$(mtime_of "$bin_out/start-cmux-profiling")"
m_open="$(mtime_of "$bin_out/cmux-open-url")"
m_tar="$(mtime_of "$res_out/code-mode.tar.xz")"
m_lic="$(mtime_of "$res_out/toolchain-licenses/zig-0.16.0/LICENSE")"
printf 'stale\n' > "$bin_out/cmux-code-mode-mcp"

run_cli >/dev/null || fail "bundle-cli-resources warm run 2 failed"
[[ "$(mtime_of "$bin_out/start-cmux-profiling")" == "$m_prof" ]] || fail "warm run rewrote unchanged Resources/bin file"
[[ "$(mtime_of "$bin_out/cmux-open-url")" == "$m_open" ]] || fail "warm run rewrote unchanged url-open shim"
[[ "$(mtime_of "$res_out/code-mode.tar.xz")" == "$m_tar" ]] || fail "warm run rewrote unchanged code-mode.tar.xz"
[[ "$(mtime_of "$res_out/toolchain-licenses/zig-0.16.0/LICENSE")" == "$m_lic" ]] || fail "warm run rewrote unchanged toolchain notice"
[[ ! -e "$bin_out/cmux-code-mode-mcp" ]] || fail "warm run failed to prune obsolete owned helper"

printf '#!/bin/sh\necho prof-v2\n' > "$cli_dir/repo/Resources/bin/start-cmux-profiling"
run_cli >/dev/null || fail "bundle-cli-resources run 3 failed"
grep -q "prof-v2" "$bin_out/start-cmux-profiling" || fail "edited Resources/bin file was not updated"

echo "PASS: xcode phase warm-cache and universal parallel builds"
