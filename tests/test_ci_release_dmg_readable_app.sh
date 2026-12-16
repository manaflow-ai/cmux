#!/usr/bin/env bash
# Every user on the Mac must be able to read the app in the release DMG, as nightly's
# notarize-nightly-dmg.sh already makes it (cmux-infra#4423). verify-dmg-artifact.sh refuses an app
# with owner-only entries: release run 49676786085 (rc/v2.0.0-latest, arm64 and universal) failed with
# "Shipped app has entries other users cannot read, first: .../cmux.app/Contents/embedded.provisionprofile",
# the profile copied from a mktemp (0600) file. create-dmg keeps the app's modes, and modes are not part of
# the signature, so the step opens the bundle up after stapling and before create-dmg.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="$ROOT_DIR/.github/workflows/release.yml"

line_of() {
  { grep -n -F -- "$1" "$WORKFLOW" || true; } | head -1 | cut -d: -f1
}

staple_line="$(line_of 'xcrun stapler staple "$APP_PATH"')"
chmod_line="$(line_of 'chmod -R u+rwX,go+rX,go-w "$APP_PATH"')"
create_line="$(line_of 'create-dmg \')"

if [ -z "$staple_line" ] || [ -z "$create_line" ]; then
  echo "FAIL: release.yml no longer has the app staple and create-dmg lines this test expects" >&2
  exit 1
fi
if [ -z "$chmod_line" ] || [ "$chmod_line" -le "$staple_line" ] || [ "$chmod_line" -ge "$create_line" ]; then
  echo "FAIL: release.yml must make the stapled app readable by every user before create-dmg (staple=$staple_line chmod=${chmod_line:-none} create=$create_line)" >&2
  exit 1
fi
if grep -Fq 'cp "$TMP_PROFILE" "$PROFILE_PATH"' "$WORKFLOW"; then
  echo "FAIL: release.yml copies the provisioning profile with its mktemp mode (0600); install it 0644" >&2
  exit 1
fi
if ! grep -Fq 'install -m 0644 "$TMP_PROFILE" "$PROFILE_PATH"' "$WORKFLOW"; then
  echo "FAIL: release.yml must install the provisioning profile 0644" >&2
  exit 1
fi

echo "PASS: the release DMG's app is readable by every user"
