#!/bin/sh
# Build ghostty-web.wasm: Ghostty at the pinned commit, plus ghostty.patch.
#
#   ghostty-renderer/build.sh OUT.wasm [safe|small|fast|debug]
#
# It needs zig 0.17.0 and network access for the pinned sources.
set -eu
commit=3b9972e41e7644502d808d324c3ba61697d490cd
here=$(cd "$(dirname "$0")" && pwd)
out=$1
optimize=${2:-safe}
src=${GHOSTTY_WEB_SRC:-${TMPDIR:-/tmp}/ghostty-web-src}

if [ ! -d "$src/.git" ]; then
  git init -q "$src"
  git -C "$src" remote add origin https://github.com/ghostty-org/ghostty.git
fi
if ! git -C "$src" cat-file -e "$commit^{commit}" 2>/dev/null; then
  git -C "$src" fetch -q --depth 1 origin "$commit"
fi
git -C "$src" checkout -q -f "$commit"
git -C "$src" clean -q -fd
git -C "$src" apply --whitespace=nowarn "$here/ghostty.patch"

cd "$src"
zig build -Demit-web-renderer -Dtarget=wasm32-wasi -Dapp-runtime=none -Demit-lib-vt -Doptimize="$optimize" --prefix "$src/out" >&2
cp "$src/out/bin/ghostty-web.wasm" "$out"
