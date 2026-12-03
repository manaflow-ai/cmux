#!/usr/bin/env bash
# The cmux gallery (webviews' gallery and the React pages), built on a fleet Mac for the gallery host.
#
#   cmux-ci run --script scripts/ci/gallery-build.sh --class light --ref SHA --artifact .gallery-out
#
# The gallery host (manaflow-ai/cmux-gallery on cmux-lawrence) built every pushed branch's gallery itself, about
# 130 % CPU for 2-3 minutes a build, 400 builds taking 69,491 s, on the host that also runs the build controller.
# That host kernel-panicked 13 times from 2026-11-24 to 12-01 under its load. Now the host asks a fleet Mac for the
# build and only serves the result. Writes CMUX_GALLERY_OUT_DIR (default .gallery-out at the checkout root): the
# gallery (index.html) and each page at <page>/. A pages build that fails keeps the gallery build, as the host did.
# CMUX_GALLERY_BUN: a bun to use as is (tests); else the bun webviews/package.json pins, via ensure-bun.sh.
# Test: scripts/ci/tests/gallery-build.test.sh.
set -euo pipefail
if [[ $OSTYPE == darwin* ]] && ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)); then BASH_COMPAT=50; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="${CMUX_GALLERY_OUT_DIR:-$root/.gallery-out}"
case "$out" in /*) ;; *) out="$root/$out" ;; esac

if [ -n "${CMUX_GALLERY_BUN:-}" ]; then
  bun="$CMUX_GALLERY_BUN"
else
  pin="$(python3 -I "$root/scripts/webviews_bun_version.py" "$root/webviews/package.json")"
  bin="$(mktemp -d)/bin"
  "$root/scripts/ci/ensure-bun.sh" "$pin" "$bin" >&2
  bun="$bin/bun"
fi
bun_dir="$(dirname "$bun")"
export PATH="$bun_dir:$PATH"

( cd "$root/webviews" && bash "$root/scripts/ci/bun-install.sh" --frozen-lockfile )
rm -rf "$out"
mkdir -p "$out"
( cd "$root/webviews" && CMUX_GALLERY_OUT_DIR="$out" CMUX_STRINGS_BEST_EFFORT=1 "$bun" run gallery:build )
[ -f "$out/index.html" ] || { echo "gallery-build: the gallery build wrote no index.html into $out" >&2; exit 1; }
if [ -f "$root/scripts/cmux-next/build-pages-web.sh" ]; then
  if ! ( cd "$root" && CMUX_STRINGS_BEST_EFFORT=1 /bin/sh scripts/cmux-next/build-pages-web.sh --out "$out" ); then
    echo "gallery-build: the pages build failed; the gallery is kept without some or all pages" >&2
  fi
fi
echo "gallery-build: wrote $out ($(du -sk "$out" | cut -f1) KiB)"
