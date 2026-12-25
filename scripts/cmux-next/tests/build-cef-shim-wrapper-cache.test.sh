#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies build-cef-shim.sh caches libcef_dll_wrapper.a independently of
# CEFShim sources/ABI, compiles shim .mm files and links in parallel,
# invalidates the wrapper cache on CEF artifact or arch/min-OS changes,
# handles concurrent cold builds atomically, and cleans up on link failure.
# Runs on Linux and macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SCRIPT="$ROOT/scripts/cmux-next/build-cef-shim.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }
count_lines() { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }

repo="$TMP/re po"
mkdir -p "$repo/scripts/cmux-next" "$repo/Packages/macOS/CmuxNext/CEFShim/src" \
  "$repo/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim"
cp "$SCRIPT" "$repo/scripts/cmux-next/"
printf '/* abi v1 */\n' > "$repo/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h"
for f in shim_process shim_client helper_main rb_host_helper_main browser_host_main; do
  printf '// %s v1\n' "$f" > "$repo/Packages/macOS/CmuxNext/CEFShim/src/$f.mm"
done

cef="$TMP/Library/Application Support/cef/cef_binary_test"
mkdir -p "$cef/libcef_dll/sub dir" "$cef/include"
printf '{"artifact":"cef-v1"}\n' > "$cef/CMUX-ARTIFACT.json"
printf '// a\n' > "$cef/libcef_dll/a.cc"
printf '// b\n' > "$cef/libcef_dll/sub dir/b.cc"
sdk="$TMP/S DK/MacOSX.sdk"
mkdir -p "$sdk"
cache="$TMP/Application Support/cache"
log_dir="$TMP/logs"
mkdir -p "$log_dir"

bin="$TMP/bin"
mkdir -p "$bin"
cat > "$bin/clang++" <<CXX
#!/usr/bin/env bash
[[ "\${1:-}" == --version ]] && { echo 'stub clang version 1'; exit 0; }
out="" prev="" is_wrapper=0 is_compile=0
for arg in "\$@"; do
  case "\$arg" in
    -DWRAPPING_CEF_SHARED) is_wrapper=1 ;;
    -c) is_compile=1 ;;
  esac
  case "\$prev" in
    -o) out="\$arg" ;;
  esac
  prev="\$arg"
done
if [[ -n "\${FAIL_LINK_TARGET:-}" && "\$out" == *"\$FAIL_LINK_TARGET" ]]; then
  echo "stub clang++: forced link failure for \$out" >&2
  exit 9
fi
if (( is_wrapper )); then
  echo "\$out" >> "$log_dir/wrapper-compile.log"
  printf "%s\n" "\$*" >> "$log_dir/wrapper-args.log"
elif (( is_compile )); then
  echo "\$out" >> "$log_dir/shim-compile.log"
  printf "%s\n" "\$*" >> "$log_dir/shim-args.log"
else
  echo "\$out" >> "$log_dir/link.log"
  printf "%s\t%s\n" "\$out" "\$*" >> "$log_dir/link-args.log"
fi
[[ -n "\$out" ]] && { : > "\$out"; chmod +x "\$out"; }
exit 0
CXX
cat > "$bin/xcrun" <<XCRUN
#!/usr/bin/env bash
case "\$*" in
  *--find*) echo "$bin/clang++" ;;
  *--show-sdk-path*) echo "$sdk" ;;
  *) exit 1 ;;
esac
XCRUN
printf '#!/usr/bin/env bash\necho 4\n' > "$bin/sysctl"
cat > "$bin/libtool" <<LIBTOOL
#!/usr/bin/env bash
while ((\$#)); do
  if [[ "\$1" == -o ]]; then
    echo "\$2" >> "$log_dir/libtool.log"
    : > "\$2"
    exit 0
  fi
  shift
done
exit 1
LIBTOOL
if ! command -v shasum >/dev/null; then
  printf '#!/usr/bin/env bash\n[[ "${1:-}" == -a ]] && shift 2\nexec sha256sum "$@"\n' > "$bin/shasum"
fi
chmod +x "$bin"/*

run_shim() {
  PATH="$bin:$PATH" bash "$repo/scripts/cmux-next/build-cef-shim.sh" "$cef" "$cache" 2>"$TMP/err"
}

# 1. Cold build compiles wrapper (2 files), runs libtool once, compiles 5 shim files, links 4 outputs.
out1="$(run_shim)"
[[ -d "$out1" ]] || fail "cold build returned no dir" "$(cat "$TMP/err")"
[[ "$(count_lines "$log_dir/wrapper-compile.log")" == 2 ]] || fail "expected 2 wrapper compiles, got $(count_lines "$log_dir/wrapper-compile.log")"
[[ "$(count_lines "$log_dir/libtool.log")" == 1 ]] || fail "expected 1 libtool call, got $(count_lines "$log_dir/libtool.log")"
[[ "$(count_lines "$log_dir/shim-compile.log")" == 5 ]] || fail "expected 5 shim compiles, got $(count_lines "$log_dir/shim-compile.log")"
[[ "$(count_lines "$log_dir/link.log")" == 4 ]] || fail "expected 4 link calls, got $(count_lines "$log_dir/link.log")"
[[ ! -e "$out1/libcef_dll_wrapper.a" ]] || fail "final shim dir should not duplicate libcef_dll_wrapper.a"

# 1b. Size optimization, NDEBUG, and dead-strip/export flags reach every target.
for arg_log in "$log_dir/wrapper-args.log" "$log_dir/shim-args.log"; do
  grep -q -- "-Oz" "$arg_log" || fail "missing -Oz in $arg_log" "$(cat "$arg_log")"
  grep -q -- "-DNDEBUG" "$arg_log" || fail "missing -DNDEBUG in $arg_log" "$(cat "$arg_log")"
  if grep -q -- "-O2" "$arg_log"; then
    fail "unexpected -O2 in $arg_log" "$(cat "$arg_log")"
  fi
done
dylib_line="$(grep "libcmux_cef_shim.dylib" "$log_dir/link-args.log" | head -n 1)"
[[ "$dylib_line" == *"-Wl,-dead_strip"* ]] || fail "libcmux_cef_shim.dylib missing -Wl,-dead_strip" "$dylib_line"
[[ "$dylib_line" == *"-Wl,-exported_symbol,_cmux_shim_*"* ]] || fail "libcmux_cef_shim.dylib missing -Wl,-exported_symbol,_cmux_shim_*" "$dylib_line"
for exe in cmux-cef-helper cmux-rb-host-helper cmux-chromium-host; do
  exe_line="$(grep "$exe" "$log_dir/link-args.log" | head -n 1)"
  [[ "$exe_line" == *"-Wl,-dead_strip"* ]] || fail "$exe missing -Wl,-dead_strip" "$exe_line"
  [[ "$exe_line" == *"-Wl,-no_exported_symbols"* ]] || fail "$exe missing -Wl,-no_exported_symbols" "$exe_line"
done

# 2. Warm unchanged rerun hits FINAL_DIR with zero compiler/libtool calls.
out2="$(run_shim)"
[[ "$out2" == "$out1" ]] || fail "warm hit returned different dir ($out2 vs $out1)"
[[ "$(count_lines "$log_dir/wrapper-compile.log")" == 2 ]] || fail "warm hit recompiled wrapper"
[[ "$(count_lines "$log_dir/shim-compile.log")" == 5 ]] || fail "warm hit recompiled shim"
[[ "$(count_lines "$log_dir/link.log")" == 4 ]] || fail "warm hit relinked"

# 3. Editing a shim .mm file or ABI header rebuilds shim ONLY, reusing cached libcef_dll_wrapper.a.
printf '// shim_process v2\n' > "$repo/Packages/macOS/CmuxNext/CEFShim/src/shim_process.mm"
out3="$(run_shim)"
[[ "$out3" != "$out1" && -d "$out3" ]] || fail "shim edit did not produce new output dir"
grep -q "reusing cached CEF wrapper" "$TMP/err" || fail "shim edit did not reuse cached wrapper" "$(cat "$TMP/err")"
[[ "$(count_lines "$log_dir/wrapper-compile.log")" == 2 ]] || fail "shim edit recompiled wrapper!"
[[ "$(count_lines "$log_dir/libtool.log")" == 1 ]] || fail "shim edit re-ran libtool!"
[[ "$(count_lines "$log_dir/shim-compile.log")" == 10 ]] || fail "shim edit did not compile 5 shim files"
[[ "$(count_lines "$log_dir/link.log")" == 8 ]] || fail "shim edit did not link 4 targets"

printf '/* abi v2 */\n' > "$repo/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h"
out4="$(run_shim)"
[[ "$out4" != "$out3" && -d "$out4" ]] || fail "ABI edit did not produce new output dir"
[[ "$(count_lines "$log_dir/wrapper-compile.log")" == 2 && "$(count_lines "$log_dir/libtool.log")" == 1 ]]   || fail "ABI edit unnecessarily rebuilt wrapper"

# 4. Changing CEF artifact or arch invalidates wrapper cache and rebuilds libcef_dll_wrapper.a.
printf '{"artifact":"cef-v2"}\n' > "$cef/CMUX-ARTIFACT.json"
out5="$(run_shim)"
[[ "$out5" != "$out4" ]] || fail "CEF artifact change did not produce new dir"
[[ "$(count_lines "$log_dir/wrapper-compile.log")" == 4 && "$(count_lines "$log_dir/libtool.log")" == 2 ]]   || fail "CEF artifact change did not rebuild wrapper"

out6="$(CMUX_CEF_ARCH=x86_64 run_shim)"
[[ "$out6" != "$out5" ]] || fail "arch change did not produce new dir"
[[ "$(count_lines "$log_dir/wrapper-compile.log")" == 6 && "$(count_lines "$log_dir/libtool.log")" == 3 ]]   || fail "arch change did not rebuild wrapper"

# 5. Parallel link failure fails the build and leaves no incomplete FINAL_DIR or .building temp dir.
printf '// shim_process v3\n' > "$repo/Packages/macOS/CmuxNext/CEFShim/src/shim_process.mm"
set +e
FAIL_LINK_TARGET="cmux-chromium-host" run_shim >/dev/null
rc=$?
set -e
[[ "$rc" != 0 ]] || fail "forced link failure unexpectedly exited 0"
if find "$cache" -maxdepth 1 -name '.building*' | grep -q .; then
  fail "left stale .building directory behind after link failure"
fi

# 6. Concurrent cold builds sharing a fresh cache both succeed atomically.
fresh_cache="$TMP/fresh cache"
PATH="$bin:$PATH" bash "$repo/scripts/cmux-next/build-cef-shim.sh" "$cef" "$fresh_cache" >"$TMP/p1.out" 2>"$TMP/p1.err" &
p1=$!
PATH="$bin:$PATH" bash "$repo/scripts/cmux-next/build-cef-shim.sh" "$cef" "$fresh_cache" >"$TMP/p2.out" 2>"$TMP/p2.err" &
p2=$!
wait "$p1" || fail "concurrent build 1 failed" "$(cat "$TMP/p1.err")"
wait "$p2" || fail "concurrent build 2 failed" "$(cat "$TMP/p2.err")"
[[ "$(cat "$TMP/p1.out")" == "$(cat "$TMP/p2.out")" && -f "$(cat "$TMP/p1.out")/libcmux_cef_shim.dylib" ]]   || fail "concurrent builds produced mismatched or incomplete outputs"

echo "PASS: build-cef-shim.sh wrapper cache and parallel build"
