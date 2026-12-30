#!/usr/bin/env bash
# The app FFI release stamps an xcframework with deterministic UTC git commit
# times before zipping (cx-vqwl):
# - Two runs of one commit must give byte-identical zips (non-UTC TZ proves UTC).
# - Non-header artifacts (dylib, Info.plist) get the FFI commit time.
# - Each shipped header (and its sibling module.modulemap) gets the commit time
#   of the last commit that touched that header: a Rust-only FFI commit keeps
#   unchanged header mtimes stable so warm trees avoid recompiling Swift
#   modules, while a header-modifying commit gives that header and its module
#   map the new commit time so warm trees rebuild its Clang .pcm (cx-4ncv).
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
stamp="$root/scripts/cmux-next/stamp-app-ffi-mtimes.sh"
work="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$work"'
export TZ=America/Los_Angeles

fail() { echo "FAIL: $*" >&2; exit 1; }
mtime() { python3 -I -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"; }
zipit() { # $1 = parent dir, $2 = output zip
  if command -v ditto >/dev/null 2>&1; then
    (cd "$1" && ditto -c -k --keepParent CCmuxAppFFI.xcframework "$2")
  else
    python3 -I - "$1" "$2" <<'PY'
import os, sys, zipfile
parent, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for dirpath, dirs, files in os.walk(os.path.join(parent, "CCmuxAppFFI.xcframework")):
        dirs.sort()
        for name in sorted(dirs + files):
            path = os.path.join(dirpath, name)
            z.write(path, os.path.relpath(path, parent))
PY
  fi
}

# A repository with three commits at known UTC times:
#   c1: adds two C headers + Rust implementation
#   c2: changes ONLY Rust implementation (headers untouched)
#   c3: modifies ONLY cmux_rd_ffi.h (cmux_motion_ffi.h untouched)
repo="$work/repo"
git init -q "$repo"
c1_epoch=1759920000 # 2025-10-08T10:40:00Z
c2_epoch=1759923601 # 2025-10-08T11:40:01Z (odd second)
c3_epoch=1759927202 # 2025-10-08T12:40:02Z

mkdir -p "$repo/cmux-tui/crates/cmux-rd-ffi/include" \
         "$repo/cmux-tui/crates/cmux-app-ffi/include" \
         "$repo/cmux-tui/crates/cmux-app-ffi/src" \
         "$repo/scripts/cmux-next"
cat > "$repo/scripts/cmux-next/build-app-ffi.sh" <<'SH'
headers_in=("$crates/cmux-rd-ffi/include/cmux_rd_ffi.h:CCmuxRdFFI"
            "$crates/cmux-app-ffi/include/cmux_motion_ffi.h:CCmuxMotionFFI")
SH
printf '#define CMUX_RD_INPUT_PACKET_MAX 4096\n' > "$repo/cmux-tui/crates/cmux-rd-ffi/include/cmux_rd_ffi.h"
printf 'int cmux_motion_step(int x);\n' > "$repo/cmux-tui/crates/cmux-app-ffi/include/cmux_motion_ffi.h"
printf 'pub fn impl_v1() {}\n' > "$repo/cmux-tui/crates/cmux-app-ffi/src/lib.rs"
git -C "$repo" add -A
GIT_COMMITTER_DATE="@$c1_epoch +0000" GIT_AUTHOR_DATE="@$c1_epoch +0000" \
  git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "c1: initial ffi"
c1="$(git -C "$repo" rev-parse HEAD)"

printf 'pub fn impl_v2() {}\n' > "$repo/cmux-tui/crates/cmux-app-ffi/src/lib.rs"
git -C "$repo" add -A
GIT_COMMITTER_DATE="@$c2_epoch +0000" GIT_AUTHOR_DATE="@$c2_epoch +0000" \
  git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "c2: rust-only change"
c2="$(git -C "$repo" rev-parse HEAD)"

printf '#define CMUX_RD_INPUT_PACKET_MAX 8192\n' > "$repo/cmux-tui/crates/cmux-rd-ffi/include/cmux_rd_ffi.h"
git -C "$repo" add -A
GIT_COMMITTER_DATE="@$c3_epoch +0000" GIT_AUTHOR_DATE="@$c3_epoch +0000" \
  git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "c3: rd header change"
c3="$(git -C "$repo" rev-parse HEAD)"

make_xcf() { # $1 = parent dir
  local rd="$1/CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers/CCmuxRdFFI"
  local mo="$1/CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers/CCmuxMotionFFI"
  mkdir -p "$rd" "$mo"
  printf '#define CMUX_RD_INPUT_PACKET_MAX 4096\n' > "$rd/cmux_rd_ffi.h"
  printf 'module CCmuxRdFFI { header "cmux_rd_ffi.h" }\n' > "$rd/module.modulemap"
  printf 'int cmux_motion_step(int x);\n' > "$mo/cmux_motion_ffi.h"
  printf 'module CCmuxMotionFFI { header "cmux_motion_ffi.h" }\n' > "$mo/module.modulemap"
  printf 'lib' > "$1/CCmuxAppFFI.xcframework/macos-arm64_x86_64/libcmux_app_ffi.dylib"
  printf '<plist/>' > "$1/CCmuxAppFFI.xcframework/Info.plist"
}
rd_header="CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers/CCmuxRdFFI/cmux_rd_ffi.h"
rd_map="CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers/CCmuxRdFFI/module.modulemap"
mo_header="CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers/CCmuxMotionFFI/cmux_motion_ffi.h"
mo_map="CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers/CCmuxMotionFFI/module.modulemap"
headers_dir="CCmuxAppFFI.xcframework/macos-arm64_x86_64/Headers"
dylib="CCmuxAppFFI.xcframework/macos-arm64_x86_64/libcmux_app_ffi.dylib"
plist="CCmuxAppFFI.xcframework/Info.plist"

# 1. Run A and run B of commit 2 (Rust-only), built at different wall times -> byte-identical zips.
for run in a b; do
  mkdir -p "$work/$run"
  make_xcf "$work/$run"
  [[ "$run" == b ]] && find "$work/$run" -exec touch -t 203001020304.05 {} +
  (cd "$repo" && bash "$stamp" "$work/$run/CCmuxAppFFI.xcframework" "$c2")
  zipit "$work/$run" "$work/$run.zip"
done
cmp -s "$work/a.zip" "$work/b.zip" || fail "two runs of commit $c2 gave different zip bytes"

# 2. On Rust-only commit c2: dylib & Info.plist get c2_epoch, while untouched headers & modulemaps keep c1_epoch.
[[ "$(mtime "$work/a/$dylib")" == "$c2_epoch" ]] || fail "c2 dylib mtime $(mtime "$work/a/$dylib"), want $c2_epoch"
[[ "$(mtime "$work/a/$plist")" == "$c2_epoch" ]] || fail "c2 plist mtime $(mtime "$work/a/$plist"), want $c2_epoch"
for p in "$rd_header" "$rd_map" "$mo_header" "$mo_map" "$headers_dir"; do
  [[ "$(mtime "$work/a/$p")" == "$c1_epoch" ]] || fail "c2 unchanged $p mtime $(mtime "$work/a/$p"), want $c1_epoch"
done

# 3. On header-modifying commit c3: changed rd header + its modulemap + Headers dir advance to c3_epoch,
#    while untouched motion header + its modulemap stay at c1_epoch.
mkdir -p "$work/c3"
make_xcf "$work/c3"
(cd "$repo" && bash "$stamp" "$work/c3/CCmuxAppFFI.xcframework" "$c3")
for p in "$rd_header" "$rd_map" "$headers_dir" "$dylib" "$plist"; do
  [[ "$(mtime "$work/c3/$p")" == "$c3_epoch" ]] || fail "c3 changed $p mtime $(mtime "$work/c3/$p"), want $c3_epoch"
done
for p in "$mo_header" "$mo_map"; do
  [[ "$(mtime "$work/c3/$p")" == "$c1_epoch" ]] || fail "c3 untouched $p mtime $(mtime "$work/c3/$p"), want $c1_epoch"
done

# 4. Fallback when a repo has no tracked headers matching the xcframework: every file gets commit time.
empty_repo="$work/empty_repo"
git init -q "$empty_repo"
GIT_COMMITTER_DATE="@$c2_epoch +0000" GIT_AUTHOR_DATE="@$c2_epoch +0000" \
  git -C "$empty_repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m empty
e1="$(git -C "$empty_repo" rev-parse HEAD)"
mkdir -p "$work/empty"
make_xcf "$work/empty"
(cd "$empty_repo" && bash "$stamp" "$work/empty/CCmuxAppFFI.xcframework" "$e1")
while IFS= read -r path; do
  [[ "$(mtime "$path")" == "$c2_epoch" ]] || fail "fallback $path has mtime $(mtime "$path"), want $c2_epoch"
done < <(find "$work/empty/CCmuxAppFFI.xcframework")

echo "stamp-app-ffi-mtimes.test.sh: ok"
