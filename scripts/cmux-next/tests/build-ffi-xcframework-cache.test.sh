#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/build-ffi-xcframework-cache.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Copy scripts under test into a minimal fixture repo.
fixture="$tmp/repo"
mkdir -p \
  "$fixture/scripts/cmux-next" \
  "$fixture/cmux-tui/crates/cmux-layout-reducer-ffi/include" \
  "$fixture/cmux-tui/crates/cmux-rd-ffi/include" \
  "$tmp/bin"

cp "$repo_root/scripts/cmux-next/build-layout-reducer-ffi.sh" "$fixture/scripts/cmux-next/"
cp "$repo_root/scripts/cmux-next/build-rd-ffi.sh" "$fixture/scripts/cmux-next/"
chmod +x "$fixture/scripts/cmux-next/build-layout-reducer-ffi.sh" "$fixture/scripts/cmux-next/build-rd-ffi.sh"

cat >"$fixture/cmux-tui/crates/cmux-layout-reducer-ffi/include/cmux_layout_reducer_ffi.h" <<'EOF'
int cmux_layout_reducer_init(void);
EOF

cat >"$fixture/cmux-tui/crates/cmux-rd-ffi/include/cmux_rd_ffi.h" <<'EOF'
int cmux_rd_init(void);
EOF

log="$tmp/calls.log"
: >"$log"

cat >"$tmp/bin/rustup" <<'EOF'
#!/usr/bin/env bash
printf 'aarch64-apple-darwin
x86_64-apple-darwin
aarch64-apple-ios
aarch64-apple-ios-sim
'
EOF

cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "cargo $*" >>"$TEST_LOG"
# Verify --locked is always passed.
locked=0
target=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --locked) locked=1; shift ;;
    --target) target="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ "$locked" -eq 1 ]] || { echo "error: cargo invoked without --locked" >&2; exit 99; }
mkdir -p "$CARGO_TARGET_DIR/$target/release"
lib="$CARGO_TARGET_DIR/$target/release/$TEST_LIB_NAME"
# Only rewrite archive when content fixture changes (mimics warm cargo no-op).
if [[ ! -f "$lib" ]] || ! cmp -s "$TEST_LIB_SRC" "$lib"; then
  cp "$TEST_LIB_SRC" "$lib"
fi
EOF

cat >"$tmp/bin/clang" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "clang $*" >>"$TEST_LOG"
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'fake-obj
' >"$out"
EOF

cat >"$tmp/bin/libtool" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "libtool $*" >>"$TEST_LOG"
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'fake-archive
' >"$out"
EOF

cat >"$tmp/bin/lipo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "lipo $*" >>"$TEST_LOG"
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -output) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'fake-universal
' >"$out"
EOF

cat >"$tmp/bin/nm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "nm $*" >>"$TEST_LOG"
printf '0000000000000000 T _cmux_rd_init
'
EOF

cat >"$tmp/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--sdk" ]]; then
  printf '/fake/sdk/%s
' "${2:-unknown}"
  exit 0
fi
tool="$1"; shift
exec "$tool" "$@"
EOF

cat >"$tmp/bin/xcodebuild" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "xcodebuild $*" >>"$TEST_LOG"
if [[ "${TEST_FAIL_XCODEBUILD:-0}" == "1" ]]; then
  exit 1
fi
out=""
lib=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -output) out="$2"; shift 2 ;;
    -library) lib="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$out/macos-arm64"
printf '<plist/>
' >"$out/Info.plist"
cp "$lib" "$out/macos-arm64/$(basename "$lib")"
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

# ---- Test 1: build-layout-reducer-ffi.sh ----
layout_out="$tmp/out-layout"
printf 'lib-v1
' >"$tmp/layout.a"
export TEST_LIB_NAME="libcmux_layout_reducer_ffi.a"
export TEST_LIB_SRC="$tmp/layout.a"

# 1a. Cold build runs clang, libtool, xcodebuild and writes stamp.
: >"$log"
out1="$(CMUX_LAYOUT_REDUCER_FFI_ARCHS=arm64 CMUX_LAYOUT_REDUCER_FFI_OUT="$layout_out" \
  bash "$fixture/scripts/cmux-next/build-layout-reducer-ffi.sh")"
[[ "$out1" == "built $layout_out/CCmuxLayoutReducerFFI.xcframework" ]]
assert_count cargo 1 "layout cold"
assert_count clang 1 "layout cold"
assert_count xcodebuild 1 "layout cold"
[[ -f "$layout_out/CCmuxLayoutReducerFFI.xcframework.stamp" ]]

# 1b. Warm unchanged rebuild skips clang, libtool, xcodebuild.
: >"$log"
out2="$(CMUX_LAYOUT_REDUCER_FFI_ARCHS=arm64 CMUX_LAYOUT_REDUCER_FFI_OUT="$layout_out" \
  bash "$fixture/scripts/cmux-next/build-layout-reducer-ffi.sh")"
[[ "$out2" == "built $layout_out/CCmuxLayoutReducerFFI.xcframework" ]]
assert_count cargo 1 "layout warm"
assert_count clang 0 "layout warm"
assert_count libtool 0 "layout warm"
assert_count xcodebuild 0 "layout warm"

# 1c. Changing staticlib invalidates stamp and rebuilds.
printf 'lib-v2
' >"$tmp/layout.a"
: >"$log"
CMUX_LAYOUT_REDUCER_FFI_ARCHS=arm64 CMUX_LAYOUT_REDUCER_FFI_OUT="$layout_out" \
  bash "$fixture/scripts/cmux-next/build-layout-reducer-ffi.sh" >/dev/null
assert_count clang 1 "layout lib change"
assert_count xcodebuild 1 "layout lib change"

# 1d. Deleting inner archive binary invalidates cache even when Info.plist & stamp exist.
rm -f "$layout_out/CCmuxLayoutReducerFFI.xcframework/macos-arm64/libcmux_layout_reducer_ffi.a"
: >"$log"
CMUX_LAYOUT_REDUCER_FFI_ARCHS=arm64 CMUX_LAYOUT_REDUCER_FFI_OUT="$layout_out" \
  bash "$fixture/scripts/cmux-next/build-layout-reducer-ffi.sh" >/dev/null
assert_count xcodebuild 1 "layout missing inner archive"

# 1e. Failed xcodebuild clears stamp so subsequent run rebuilds.
printf 'lib-v3
' >"$tmp/layout.a"
: >"$log"
if TEST_FAIL_XCODEBUILD=1 CMUX_LAYOUT_REDUCER_FFI_ARCHS=arm64 CMUX_LAYOUT_REDUCER_FFI_OUT="$layout_out" \
  bash "$fixture/scripts/cmux-next/build-layout-reducer-ffi.sh" >/dev/null 2>&1; then
  echo "FAIL [layout fail xcodebuild]: expected failure" >&2
  exit 1
fi
[[ ! -f "$layout_out/CCmuxLayoutReducerFFI.xcframework.stamp" ]]

# ---- Test 2: build-rd-ffi.sh ----
rd_out="$tmp/out-rd"
printf 'rd-v1
' >"$tmp/rd.a"
export TEST_LIB_NAME="libcmux_rd_ffi.a"
export TEST_LIB_SRC="$tmp/rd.a"

# 2a. Cold build runs clang, libtool, nm, xcodebuild and prints path.
: >"$log"
rd_path1="$(CMUX_RD_FFI_ARCHS=arm64 CMUX_RD_FFI_OUT="$rd_out" \
  bash "$fixture/scripts/cmux-next/build-rd-ffi.sh" --print-path)"
[[ "$rd_path1" == "$rd_out/CCmuxRdFFI.xcframework" ]]
assert_count cargo 1 "rd cold"
assert_count clang 1 "rd cold"
assert_count nm 1 "rd cold"
assert_count xcodebuild 1 "rd cold"

# 2b. Warm unchanged rebuild skips clang, libtool, nm, xcodebuild and preserves --print-path.
: >"$log"
rd_path2="$(CMUX_RD_FFI_ARCHS=arm64 CMUX_RD_FFI_OUT="$rd_out" \
  bash "$fixture/scripts/cmux-next/build-rd-ffi.sh" --print-path)"
[[ "$rd_path2" == "$rd_out/CCmuxRdFFI.xcframework" ]]
assert_count cargo 1 "rd warm"
assert_count clang 0 "rd warm"
assert_count nm 0 "rd warm"
assert_count xcodebuild 0 "rd warm"

# 2c. Header edit invalidates stamp and rebuilds.
printf 'int cmux_rd_init(void); /* v2 */
' >"$fixture/cmux-tui/crates/cmux-rd-ffi/include/cmux_rd_ffi.h"
: >"$log"
CMUX_RD_FFI_ARCHS=arm64 CMUX_RD_FFI_OUT="$rd_out" \
  bash "$fixture/scripts/cmux-next/build-rd-ffi.sh" >/dev/null
assert_count clang 1 "rd header change"
assert_count xcodebuild 1 "rd header change"

echo "PASS: build-ffi-xcframework-cache.test.sh"
