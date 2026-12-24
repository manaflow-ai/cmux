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
# bun-darwin-x64, universal, ...); when unset, ARCHS / NIGHTLY_COMPILE_ARCHS
# containing both arm64 and x86_64 selects universal (lipo of arm64 + x64),
# x86_64 alone selects bun-darwin-x64, and otherwise the host default is used.
# scripts/cmux-next/bundle-acpmux.sh places the output in the app, and
# scripts/sign-cmux-bundle-helpers.sh signs it with every other Mach-O in bin/
# (cmux-helper.entitlements allows the JIT bun's runtime needs).
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
SRC="$ROOT/cloud-ts"
OUT="$SRC/out/cmux-cloud-v2-bridge"
TARGET="${CMUX_CLOUD_V2_BRIDGE_TARGET:-}"
if [ -z "$TARGET" ]; then
  archs_hint="${ARCHS:-${NIGHTLY_COMPILE_ARCHS:-}}"
  has_arm64=0
  has_x86_64=0
  case " $archs_hint " in
    *" arm64 "*) has_arm64=1 ;;
  esac
  case " $archs_hint " in
    *" x86_64 "*) has_x86_64=1 ;;
  esac
  if [ "$has_arm64" = 1 ] && [ "$has_x86_64" = 1 ]; then
    TARGET="universal"
  elif [ "$has_x86_64" = 1 ]; then
    TARGET="bun-darwin-x64"
  fi
fi
MODE=build
case "${1:-}" in
  "") ;;
  --force) MODE=force ;;
  --verify) MODE=verify ;;
  --path) echo "$OUT"; exit 0 ;;
  -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
  *) echo "usage: $0 [--force | --verify | --path]" >&2; exit 2 ;;
esac

# Every file the compile reads, by content: the bridge, the two packages it imports and the
# tsconfig that resolves them. Tests are not compiled in. Computed in one python3 -I pass
# (byte-identical key) instead of find/sort/xargs/3x shasum/2x cut forks.
source_key() {
  python3 -I - "$SRC" "${TARGET:-host}" <<'PY'
import hashlib
import os
import sys

src_root, target = sys.argv[1], sys.argv[2]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


files = []
for top in ("apps/cmux-bridge/src", "packages/protocol/src", "packages/client/src"):
    abs_top = os.path.join(src_root, top)
    if not os.path.isdir(abs_top):
        continue
    stack = [(top, abs_top)]
    while stack:
        rel_dir, abs_dir = stack.pop()
        with os.scandir(abs_dir) as it:
            for entry in it:
                rel = f"{rel_dir}/{entry.name}"
                if entry.is_dir(follow_symlinks=False):
                    stack.append((rel, entry.path))
                elif (
                    entry.is_file(follow_symlinks=False)
                    and (entry.name.endswith(".ts") or entry.name.endswith(".tsx") or entry.name.endswith(".json"))
                    and not entry.name.endswith(".test.ts")
                ):
                    files.append((rel, entry.path))
files.sort()

h = hashlib.sha256()
for rel, full_path in files:
    h.update(f"{sha_file(full_path)}  {rel}\n".encode("utf-8", "surrogateescape"))
h.update(f"{sha_file(os.path.join(src_root, 'tsconfig.json'))} tsconfig.json\n".encode("utf-8"))
h.update(f"target {target}\n".encode("utf-8"))
print(h.hexdigest())
PY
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
tmp_arm64="$OUT.tmp.arm64.$$"
tmp_x64="$OUT.tmp.x64.$$"
trap 'rm -f "$tmp" "$tmp_arm64" "$tmp_x64"' EXIT
(
  cd "$SRC"
  if [ "$TARGET" = "universal" ]; then
    command -v lipo >/dev/null 2>&1 || { echo "error: universal Cloud v2 bridge needs lipo on PATH" >&2; exit 1; }
    bun build --compile --target=bun-darwin-arm64 apps/cmux-bridge/src/main.ts --outfile "$tmp_arm64" &
    pid_arm64=$!
    bun build --compile --target=bun-darwin-x64 apps/cmux-bridge/src/main.ts --outfile "$tmp_x64" &
    pid_x64=$!
    rc=0
    wait "$pid_arm64" || rc=1
    wait "$pid_x64" || rc=1
    [ "$rc" -eq 0 ] || exit 1
    lipo -create -output "$tmp" "$tmp_arm64" "$tmp_x64"
  elif [ -n "$TARGET" ]; then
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
