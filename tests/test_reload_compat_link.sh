#!/usr/bin/env bash
# Regression test: reload.sh used `rm -rf /tmp/cmux-<tag>` before recreating
# its DerivedData compatibility link. A link or directory another account left
# there made the reload stop before measurement with Permission denied. The
# helper must preserve that entry and let the reload continue.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT_DIR/scripts/lib/reload-compat-link.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
export TMPDIR="$TMP_DIR"
LINK="$TMP_DIR/cmux-probe"
TARGET_ONE="$TMP_DIR/derived-one"
TARGET_TWO="$TMP_DIR/derived-two"
mkdir "$TARGET_ONE" "$TARGET_TWO"

"$HELPER" "$LINK" "$TARGET_ONE"
[[ -L "$LINK" ]] || fail "an absent compatibility path was not created"
[[ "$(readlink "$LINK")" == "$TARGET_ONE" ]] || fail "the first link points to the wrong DerivedData"

"$HELPER" "$LINK" "$TARGET_TWO"
[[ -L "$LINK" ]] || fail "the owned compatibility link was removed"
[[ "$(readlink "$LINK")" == "$TARGET_TWO" ]] || fail "the owned link was not updated"

BLOCKED="$TMP_DIR/cmux-blocked"
mkdir "$BLOCKED"
before="$(stat -c '%d:%i' "$BLOCKED")"
OUTPUT="$("$HELPER" "$BLOCKED" "$TARGET_ONE" 2>&1)"
[[ "$(stat -c '%d:%i' "$BLOCKED")" == "$before" ]] || fail "a non-link compatibility entry was removed"
[[ -d "$BLOCKED" ]] || fail "the blocked compatibility entry disappeared"
grep -qF "$BLOCKED is not owned by this account; keeping it" <<<"$OUTPUT" \
  || fail "the helper did not explain why it kept the existing entry: $OUTPUT"

OWN_LINK="$TMP_DIR/cmux-own-link"
ln -s /etc/passwd "$OWN_LINK"
"$HELPER" "$OWN_LINK" "$TARGET_ONE"
[[ "$(readlink "$OWN_LINK")" == "$TARGET_ONE" ]] \
  || fail "an owned symlink whose target is foreign was not updated"

echo "PASS: tagged reload preserves a pre-existing non-owned compatibility entry"
