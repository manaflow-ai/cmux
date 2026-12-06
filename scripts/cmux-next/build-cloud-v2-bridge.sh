#!/bin/sh
# Builds the Cloud v2 bridge the cmux-next app ships as
# Contents/Resources/bin/cmux-cloud-v2-bridge: cloud-ts/apps/cmux-bridge compiled
# into one executable with bun (`bun build --compile`). The daemon runs the
# bridge that sits beside its own executable (cmux-tui acpmux
# config/discover.rs), so an app without it offers no Cloud.
#
#   scripts/cmux-next/build-cloud-v2-bridge.sh            # build if stale
#   scripts/cmux-next/build-cloud-v2-bridge.sh --force    # rebuild
#   scripts/cmux-next/build-cloud-v2-bridge.sh --verify   # exit 1 if missing or stale (no bun needed)
#   scripts/cmux-next/build-cloud-v2-bridge.sh --path     # print the output path
#
# Output: cloud-ts/out/cmux-cloud-v2-bridge and, beside it, .key: the sha256 of
# every source file the bridge is compiled from and the target. Both are build
# output (cloud-ts/.gitignore). The bridge imports only its own sources and
# cloud-ts/packages/{protocol,client} by tsconfig paths, so the build needs no
# node_modules and no install.
#
# CMUX_CLOUD_V2_BRIDGE_TARGET names another bun target (bun-darwin-arm64,
# bun-darwin-x64, ...); the default is the host's. The app is arm64 only.
# scripts/cmux-next/bundle-acpmux.sh places the output in the app, and
# scripts/sign-cmux-bundle-helpers.sh signs it with cmux-helper-jit.entitlements
# (scoped JIT + unsigned-executable-memory entitlements required by bun).
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
SRC="$ROOT/cloud-ts"
OUT="$SRC/out/cmux-cloud-v2-bridge"
TARGET="${CMUX_CLOUD_V2_BRIDGE_TARGET:-}"
MODE=build
case "${1:-}" in
  "") ;;
  --force) MODE=force ;;
  --verify) MODE=verify ;;
  --path) echo "$OUT"; exit 0 ;;
  -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
  *) echo "usage: $0 [--force | --verify | --path]" >&2; exit 2 ;;
esac

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

# Every file the compile reads, by content: the bridge, the two packages it imports and the
# tsconfig that resolves them. Tests are not compiled in.
source_key() {
  (
    cd "$SRC"
    {
      find apps/cmux-bridge/src packages/protocol/src packages/client/src -type f \
        \( -name '*.ts' -o -name '*.tsx' -o -name '*.json' \) ! -name '*.test.ts' | LC_ALL=C sort | while IFS= read -r file; do
        printf '%s %s\n' "$(sha < "$file")" "$file"
      done
      printf '%s tsconfig.json\n' "$(sha < tsconfig.json)"
      printf 'target %s\n' "${TARGET:-host}"
    } | sha
  )
}

[ -f "$SRC/apps/cmux-bridge/src/main.ts" ] || { echo "error: $SRC/apps/cmux-bridge/src/main.ts is missing" >&2; exit 1; }
key="$(source_key)"
current() { [ -x "$OUT" ] && [ -f "$OUT.key" ] && [ "$(cat "$OUT.key")" = "$key" ]; }

if [ "$MODE" = verify ]; then
  if current; then echo "cloud v2 bridge is current ($(printf '%s' "$key" | cut -c1-12))"; exit 0; fi
  echo "error: the Cloud v2 bridge is missing or stale; run scripts/cmux-next/build-cloud-v2-bridge.sh" >&2
  exit 1
fi
if [ "$MODE" = build ] && current; then
  echo "cloud v2 bridge is current ($(printf '%s' "$key" | cut -c1-12))"
  exit 0
fi

command -v bun >/dev/null 2>&1 || { echo "error: the Cloud v2 bridge needs bun on PATH to build (the bun the web bundles use)" >&2; exit 1; }
# A person's BUN_OPTIONS preload must not be compiled into, or break, the build.
unset BUN_OPTIONS
mkdir -p "$SRC/out"
tmp="$OUT.tmp.$$"
trap 'rm -f "$tmp"' EXIT
(
  cd "$SRC"
  if [ -n "$TARGET" ]; then
    bun build --compile --target="$TARGET" apps/cmux-bridge/src/main.ts --outfile "$tmp"
  else
    bun build --compile apps/cmux-bridge/src/main.ts --outfile "$tmp"
  fi
)
[ -s "$tmp" ] || { echo "error: bun wrote no bridge" >&2; exit 1; }
chmod 755 "$tmp"
# Remove first: an in-place overwrite of a signed Mach-O leaves a stale signature.
rm -f "$OUT" "$OUT.key"
mv "$tmp" "$OUT"
printf '%s\n' "$key" > "$OUT.key"
echo "cloud v2 bridge built ($(printf '%s' "$key" | cut -c1-12)) at $OUT"
