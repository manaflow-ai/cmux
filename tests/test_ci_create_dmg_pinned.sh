#!/usr/bin/env bash
# Regression test for https://github.com/manaflow-ai/cmux/issues/387.
# Ensures release workflows pin create-dmg to an explicit version.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

WORKFLOWS=(
  "$ROOT_DIR/.github/workflows/release.yml"
  "$ROOT_DIR/.github/workflows/nightly.yml"
)

for workflow in "${WORKFLOWS[@]}"; do
  if ! grep -Eq 'npm install --global .*create-dmg@' "$workflow"; then
    echo "FAIL: $workflow must install create-dmg with an explicit version"
    exit 1
  fi

  if grep -Eq 'npm install --global[[:space:]]+create-dmg([[:space:]]|$)' "$workflow"; then
    echo "FAIL: $workflow still has unpinned create-dmg install"
    exit 1
  fi
done

# Every create-dmg install builds fs-xattr with node-gyp; it must read the running Node's own headers
# (npm_config_nodedir), never download them: nodejs.org timed out and failed Nightly macOS build /
# build-sign-notarize-nightly (runs 48696664699 and 48707998315).
for f in "$ROOT_DIR"/.github/workflows/*.yml; do
  installs="$(grep -Ec 'npm install --global .*create-dmg@' "$f" || true)"
  [ "$installs" -gt 0 ] || continue
  nodedirs="$(grep -c 'export npm_config_nodedir=' "$f" || true)"
  if [ "$nodedirs" -lt "$installs" ]; then
    echo "FAIL: $f installs create-dmg $installs time(s) but sets npm_config_nodedir $nodedirs time(s)"
    exit 1
  fi
done

echo "PASS: create-dmg install is pinned in release workflows and builds against local Node headers"
