#!/usr/bin/env bash
# The cmux-tui phase creates acpmux -> cmux. The later acpmux phase must retain
# that alias instead of replacing it with a second binary.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
bin="$TMP/app/Contents/Resources/bin"
mkdir -p "$bin"
printf '#!/bin/sh\n' > "$bin/cmux"
chmod 755 "$bin/cmux"
ln -s cmux "$bin/acpmux"
printf 'commit=%s\nsource=tree-hosted\n' "$(printf 'a%.0s' {1..40})" > "$bin/cmux-tui.version"

TARGET_BUILD_DIR="$TMP/app" UNLOCALIZED_RESOURCES_FOLDER_PATH=Contents/Resources \
  bash "$ROOT/scripts/cmux-next/bundle-acpmux.sh" >"$TMP/out" 2>&1 \
  || { cat "$TMP/out" >&2; echo 'bundle-acpmux-alias: phase failed' >&2; exit 1; }

[[ -L "$bin/acpmux" ]] || { cat "$TMP/out" >&2; echo 'bundle-acpmux-alias: acpmux was replaced' >&2; exit 1; }
[[ "$(readlink "$bin/acpmux")" == cmux ]] || { echo 'bundle-acpmux-alias: link target changed' >&2; exit 1; }
grep -qx 'source=tree-hosted' "$bin/acpmux.version" || { cat "$bin/acpmux.version" >&2; echo 'bundle-acpmux-alias: metadata was not refreshed' >&2; exit 1; }

# The Cloud v2 bridge: the one named is placed beside the daemon; a missing one is an error; with
# none to bundle a copy from another build is removed, and that is an error only when required.
bridge="$TMP/bridge"; printf '#!/bin/sh\necho bridge\n' > "$bridge"; chmod 755 "$bridge"
run() {
  TARGET_BUILD_DIR="$TMP/app" UNLOCALIZED_RESOURCES_FOLDER_PATH=Contents/Resources \
    env "$@" bash "$ROOT/scripts/cmux-next/bundle-acpmux.sh" >"$TMP/out" 2>&1
}
run CMUX_NEXT_CLOUD_V2_BRIDGE_BIN="$bridge" || { cat "$TMP/out" >&2; echo 'bundle-acpmux-alias: bridge phase failed' >&2; exit 1; }
cmp -s "$bridge" "$bin/cmux-cloud-v2-bridge" || { echo 'bundle-acpmux-alias: the named bridge was not bundled' >&2; exit 1; }
[[ -x "$bin/cmux-cloud-v2-bridge" && ! -L "$bin/cmux-cloud-v2-bridge" ]] || { echo 'bundle-acpmux-alias: the bridge is not an executable file' >&2; exit 1; }
if run CMUX_NEXT_CLOUD_V2_BRIDGE_BIN="$TMP/nope"; then echo 'bundle-acpmux-alias: a missing named bridge passed' >&2; exit 1; fi
# No bridge built and no bun: the phase and metadata helper alone have no builder.
scratch="$TMP/root"; mkdir -p "$scratch/scripts/cmux-next/lib"
cp "$ROOT/scripts/cmux-next/bundle-acpmux.sh" "$scratch/scripts/cmux-next/"
cp "$ROOT/scripts/cmux-next/lib/acpmux-alias.sh" "$scratch/scripts/cmux-next/lib/"
none() {
  TARGET_BUILD_DIR="$TMP/app" UNLOCALIZED_RESOURCES_FOLDER_PATH=Contents/Resources SRCROOT="$scratch" \
    env "$@" bash "$scratch/scripts/cmux-next/bundle-acpmux.sh" >"$TMP/out" 2>&1
}
none A=1 || { cat "$TMP/out" >&2; echo 'bundle-acpmux-alias: a build with no bridge failed' >&2; exit 1; }
[[ ! -e "$bin/cmux-cloud-v2-bridge" ]] || { echo 'bundle-acpmux-alias: a bridge from another build was kept' >&2; exit 1; }
grep -q 'offers no Cloud' "$TMP/out" || { cat "$TMP/out" >&2; echo 'bundle-acpmux-alias: the missing bridge was not said' >&2; exit 1; }
if none CMUX_NEXT_CLOUD_V2_BRIDGE_REQUIRED=1; then echo 'bundle-acpmux-alias: a required bridge that is missing passed' >&2; exit 1; fi
echo 'bundle-acpmux-alias: ok'
