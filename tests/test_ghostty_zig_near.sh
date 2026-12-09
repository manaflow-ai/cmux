#!/usr/bin/env bash
# ghostty_require_compatible_zig uses a compatible zig installed beside the PATH one (the build fleet's
# tools/zig-0.16.0 next to tools/bin/zig -> ../zig-0.17.0/zig), and still refuses when none matches (hosted#305).
set -euo pipefail
here="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/repo/ghostty" "$tmp/tools/bin" "$tmp/tools/zig-0.16.0" "$tmp/tools/zig-0.17.0"
printf '.{\n    .minimum_zig_version = "0.16.0",\n}\n' > "$tmp/repo/ghostty/build.zig.zon"
for v in 0.16.0 0.17.0; do printf '#!/bin/sh\necho %s\n' "$v" > "$tmp/tools/zig-$v/zig"; chmod +x "$tmp/tools/zig-$v/zig"; done
ln -s ../zig-0.17.0/zig "$tmp/tools/bin/zig"
export GHOSTTY_ZIG_BREW_PREFIXES="$tmp/brew"
out="$(PATH="$tmp/tools/bin:/usr/bin:/bin" CMUX_ZIG= bash -c "source '$here/scripts/ghostty-zig-version.sh'; ghostty_require_compatible_zig '$tmp/repo' >/dev/null && command -v zig && zig version")"
want="$tmp/tools/zig-0.16.0/zig
0.16.0"
[[ "$out" == "$want" ]] || { echo "FAIL: picked [$out], want the 0.16.0 beside PATH's 0.17.0"; exit 1; }
rm -rf "$tmp/tools/zig-0.16.0"
if PATH="$tmp/tools/bin:/usr/bin:/bin" CMUX_ZIG= bash -c "source '$here/scripts/ghostty-zig-version.sh'; ghostty_require_compatible_zig '$tmp/repo'" 2>/dev/null; then
  echo "FAIL: accepted zig 0.17.0 with no 0.16 install"; exit 1
fi
echo "ok: ghostty-zig-near"
