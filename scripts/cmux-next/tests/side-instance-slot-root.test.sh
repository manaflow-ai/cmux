#!/usr/bin/env bash
# A warm slot's copy under its own side root (an app on another volume) is found with no CMUX_SIDE_ROOT
# (2026-12-16: "no side instance warm-b" until CMUX_SIDE_ROOT was set).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
mkdir -p "$t/home/Library/Caches/cmux-warm/slot-b/side-root/warm-b/app.app" "$t/home/Library/Application Support/cmux-side"
copy="$t/home/Library/Caches/cmux-warm/slot-b/side-root/warm-b"
printf 'app=%s\nstate=made\n' "$copy/app.app" >"$copy/.side-instance"
got="$(env -u CMUX_SIDE_ROOT HOME="$t/home" bash "$here/side-instance.sh" path warm-b)"
[[ "$got" == *"/slot-b/side-root/warm-b/app.app" ]] || { echo "FAIL: path read '$got'"; exit 1; }
if env -u CMUX_SIDE_ROOT HOME="$t/home" bash "$here/side-instance.sh" path warm-z 2>/dev/null; then
  echo "FAIL: an unknown copy was found"; exit 1
fi
echo "PASS side-instance-slot-root"
