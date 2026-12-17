#!/usr/bin/env bash
# build-cef-shim.sh must pass every path to the compiler whole. The fleet keeps
# the CEF artifact under "/Library/Application Support", and a flag list
# flattened into one string and split again at its space cut the -I path in
# two (merge-ref step 534369170a6a7bf9874fae71, cmux#81314). Here the CEF
# directory, the cache, the SDK and the repository all have spaces in their
# paths, and a stand-in compiler fails on any -I, -isysroot, -c or -o argument
# that is not a whole, existing path. No Xcode, no network: runs on Linux too.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SCRIPT="$ROOT/scripts/cmux-next/build-cef-shim.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# Static guard: no flag list flattened to a string, and no unquoted expansion
# waived by a shellcheck disable for word splitting.
if grep -nE '\[\*\]\}|SC2086|\$COMMON_FLAGS' "$SCRIPT"; then
  echo 'build-cef-shim.sh flattens or word-splits a flag list; pass arrays as "${arr[@]}"' >&2
  exit 1
fi
if command -v shellcheck >/dev/null; then
  shellcheck -S warning -e SC2016 "$SCRIPT"
fi

# A repository copy whose own path has a space, with the inputs the script hashes.
repo="$TMP/re po"
mkdir -p "$repo/scripts/cmux-next" "$repo/Packages/macOS/CmuxNext/CEFShim/src" \
  "$repo/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim"
cp "$SCRIPT" "$repo/scripts/cmux-next/"
printf '/* abi */\n' > "$repo/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h"
for f in shim_process helper_main; do printf '// %s\n' "$f" > "$repo/Packages/macOS/CmuxNext/CEFShim/src/$f.mm"; done

cef="$TMP/Library/Application Support/cef/cef_binary_test"
mkdir -p "$cef/libcef_dll/sub dir" "$cef/include"
printf '{"artifact":"test"}\n' > "$cef/CMUX-ARTIFACT.json"
printf '// a\n' > "$cef/libcef_dll/a.cc"
printf '// b\n' > "$cef/libcef_dll/sub dir/b.cc"
sdk="$TMP/S DK/MacOSX.sdk"; mkdir -p "$sdk"
cache="$TMP/Application Support/cache"

bin="$TMP/bin"; mkdir -p "$bin"
cat > "$bin/clang++" <<'CXX'
#!/usr/bin/env bash
[[ "${1:-}" == --version ]] && { echo 'stub clang version 1'; exit 0; }
out="" prev=""
for arg in "$@"; do
  case "$prev" in
    -isysroot|-c) [[ -e "$arg" ]] || { echo "stub clang++: $prev path is not whole: [$arg]" >&2; exit 2; } ;;
    -o) out="$arg"; [[ -d "$(dirname "$arg")" ]] || { echo "stub clang++: -o dir is not whole: [$arg]" >&2; exit 2; } ;;
  esac
  case "$arg" in
    -I*) [[ -d "${arg#-I}" ]] || { echo "stub clang++: -I path is not whole: [$arg]" >&2; exit 2; } ;;
    -*) ;;
    *) case "$prev" in -arch|-isysroot|-c|-o|-install_name|-framework) ;; *)
         [[ -e "$arg" || "$arg" == *.o || "$arg" == *.a ]] || { echo "stub clang++: stray argument (a split path?): [$arg]" >&2; exit 2; } ;;
       esac ;;
  esac
  prev="$arg"
done
[[ -n "$out" ]] && { : > "$out"; chmod +x "$out"; }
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
printf '#!/usr/bin/env bash\necho 2\n' > "$bin/sysctl"
cat > "$bin/libtool" <<'LIBTOOL'
#!/usr/bin/env bash
while (($#)); do [[ "$1" == -o ]] && { : > "$2"; exit 0; }; shift; done
exit 1
LIBTOOL
if ! command -v shasum >/dev/null; then
  printf '#!/usr/bin/env bash\n[[ "${1:-}" == -a ]] && shift 2\nexec sha256sum "$@"\n' > "$bin/shasum"
fi
chmod +x "$bin"/*

set +e
out=$(PATH="$bin:$PATH" bash "$repo/scripts/cmux-next/build-cef-shim.sh" "$cef" "$cache" 2>"$TMP/err")
status=$?
set -e
if ((status != 0)); then
  echo "build-cef-shim.sh failed ($status) with spaces in its paths:" >&2
  cat "$TMP/err" >&2
  exit 1
fi
if grep -q 'not whole\|stray argument' "$TMP/err"; then cat "$TMP/err" >&2; exit 1; fi
for f in libcmux_cef_shim.dylib cmux-cef-helper cmux-rb-host-helper cmux-chromium-host; do
  [[ -e "$out/$f" ]] || { echo "missing $f in [$out]" >&2; cat "$TMP/err" >&2; exit 1; }
done
echo 'build-cef-shim paths: ok'
