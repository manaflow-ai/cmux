#!/usr/bin/env bash
# Regression test for https://github.com/manaflow-ai/cmux/issues/387.
# Ensures release workflows pin create-dmg to an explicit version.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# nightly.yml runs its create-dmg install as scripts/ci/nightly-steps/install-create-dmg.sh; read it inline.
NIGHTLY_TEXT="$(mktemp)"
trap 'rm -f "$NIGHTLY_TEXT"' EXIT
python3 "$ROOT_DIR/tests/nightly_workflow_text.py" > "$NIGHTLY_TEXT"

WORKFLOWS=(
  "$ROOT_DIR/.github/workflows/release.yml"
  "$NIGHTLY_TEXT"
)

label() {
  if [ "$1" = "$NIGHTLY_TEXT" ]; then echo "$ROOT_DIR/.github/workflows/nightly.yml"; else echo "$1"; fi
}

for workflow in "${WORKFLOWS[@]}"; do
  if ! grep -Eq 'npm install --global .*create-dmg@' "$workflow"; then
    echo "FAIL: $(label "$workflow") must install create-dmg with an explicit version"
    exit 1
  fi

  if grep -Eq 'npm install --global[[:space:]]+create-dmg([[:space:]]|$)' "$workflow"; then
    echo "FAIL: $(label "$workflow") still has unpinned create-dmg install"
    exit 1
  fi
done

# Every create-dmg install builds fs-xattr with node-gyp; it must read the running Node's own headers
# (npm_config_nodedir), never download them: nodejs.org answered 403 and failed cmux NEXT Stable / sign
# (run 46615881333).
for f in "$ROOT_DIR"/.github/workflows/*.yml "$ROOT_DIR"/scripts/ci/nightly-steps/*.sh; do
  installs="$(grep -Ec 'npm install --global .*create-dmg@' "$f" || true)"
  [ "$installs" -gt 0 ] || continue
  nodedirs="$(grep -c 'export npm_config_nodedir=' "$f" || true)"
  if [ "$nodedirs" -lt "$installs" ]; then
    echo "FAIL: $f installs create-dmg $installs time(s) but sets npm_config_nodedir $nodedirs time(s)"
    exit 1
  fi
done

echo "PASS: create-dmg install is pinned in release workflows and builds against local Node headers"
