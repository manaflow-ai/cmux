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

# The install builds fs-xattr with the headers the runner's node ships, never a nodejs.org download.
STUB="$(mktemp -d)"
trap 'rm -f "$NIGHTLY_TEXT"; rm -rf "$STUB"' EXIT
mkdir -p "$STUB/node/bin" "$STUB/node/include/node" "$STUB/runner" "$STUB/bin"
: > "$STUB/node/include/node/node.h"
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/node/bin/node"
printf '#!/usr/bin/env bash\necho "${npm_config_nodedir:-unset}" > "%s/nodedir"\n' "$STUB" > "$STUB/bin/npm"
chmod +x "$STUB/node/bin/node" "$STUB/bin/npm"
PATH="$STUB/node/bin:$STUB/bin:$PATH" RUNNER_TEMP="$STUB/runner" GITHUB_PATH="$STUB/github_path" CREATE_DMG_VERSION=0.0.0 \
  bash "$ROOT_DIR/scripts/ci/nightly-steps/install-create-dmg.sh"
if [ "$(cat "$STUB/nodedir")" != "$(cd "$STUB/node" && pwd)" ]; then
  echo "FAIL: install-create-dmg.sh must point node-gyp at the running node's own headers (npm_config_nodedir), got $(cat "$STUB/nodedir")"
  exit 1
fi

echo "PASS: create-dmg install is pinned in release workflows and builds against local node headers"
