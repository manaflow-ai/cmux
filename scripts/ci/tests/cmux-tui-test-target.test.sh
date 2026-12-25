#!/usr/bin/env bash
# Exercise the canonical save helper without building Cargo or accessing R2.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
repo="$TMP/repo"
mkdir -p "$repo/scripts/ci" "$repo/cmux-tui" "$TMP/bin"
cp "$ROOT/scripts/ci/cmux-tui-test-target.sh" "$repo/scripts/ci/"
touch "$repo/cmux-tui/rust-toolchain.toml" "$repo/scripts/ci/zig-tarballs.sha256"
export CALLS="$TMP/calls" TARGET="$repo/cmux-tui/target"
unset CARGO_BUILD_TARGET_DIR CARGO_BUILD_BUILD_DIR
cat > "$TMP/bin/curl" <<'SH'
#!/bin/bash
exit "${STUB_KEY_EXISTS:-1}"
SH
cat > "$TMP/bin/du" <<'SH'
#!/bin/bash
if [[ "$1" == -sxk ]]; then
  # Pruning is required before measuring. The second read sees prewarm growth.
  [[ ! -d "$TARGET/debug/incremental" ]] || exit 2
  if grep -q prewarm "$CALLS"; then
    gib="$STUB_AFTER_GIB"; extra="$STUB_AFTER_EXTRA_KIB"
  else
    gib="$STUB_BEFORE_GIB"; extra="$STUB_BEFORE_EXTRA_KIB"
  fi
  case "$gib" in
    fail) exit 2 ;;
    empty) exit 0 ;;
    malformed) echo "bad $TARGET" ;;
    *) echo "$((gib * 1048576 + extra)) $TARGET" ;;
  esac
else
  echo "stub $TARGET"
fi
SH
cat > "$repo/scripts/ci/timeout.sh" <<'SH'
#!/bin/bash
if [[ "$*" == *"cargo build"* ]]; then
  echo prewarm >> "$CALLS"
  mkdir -p "$TARGET/debug/incremental"
elif [[ "$*" == *"r2-cache.sh save"* ]]; then
  echo save >> "$CALLS"
else
  exit 2
fi
SH
cat > "$repo/scripts/blacksmith-testbox-source-mtimes.py" <<'PY'
import os
with open(os.environ["CALLS"], "a") as f:
    f.write("manifest\n")
PY
chmod +x "$TMP/bin/"*
run() {
  rm -rf "$TARGET"
  mkdir -p "$TARGET/debug/incremental"
  : > "$CALLS"
  CARGO_TARGET_DIR= PATH="$TMP/bin:$PATH" GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux \
    GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feat-cmux-next \
    CMUX_TUI_TEST_TARGET_MAX_GIB=28 STUB_BEFORE_GIB="$1" STUB_AFTER_GIB="$2" STUB_KEY_EXISTS="$3" \
    STUB_BEFORE_EXTRA_KIB="${4:-0}" STUB_AFTER_EXTRA_KIB="${5:-0}" \
    bash "$repo/scripts/ci/cmux-tui-test-target.sh" save > "$TMP/out"
}
run 40 40 1
[[ ! -s "$CALLS" ]]
grep -q 'save_refused_over_cap=1' "$TMP/out"
run 26 40 1
[[ "$(cat "$CALLS")" == prewarm ]]
grep -q 'save_refused_over_cap=1' "$TMP/out"
run 26 28 1
[[ "$(cat "$CALLS")" == "$(printf 'prewarm\nmanifest\nsave')" ]]
[[ ! -d "$TARGET/debug/incremental" ]]
run 40 40 0
[[ ! -s "$CALLS" && -d "$TARGET/debug/incremental" ]]
grep -q 'already has' "$TMP/out"
if run fail 40 1; then
  echo "size read failure must fail the save" >&2; exit 1
fi
[[ ! -s "$CALLS" ]]
# The cap is in GiB but du reports KiB: never round down before comparing.
run 28 28 1 1 1
[[ ! -s "$CALLS" ]]
grep -q 'save_refused_over_cap=1' "$TMP/out"
run 28 28 1 0 1
[[ "$(cat "$CALLS")" == prewarm ]]
grep -q 'save_refused_over_cap=1' "$TMP/out"
run 28 28 1 -1 -1
[[ "$(cat "$CALLS")" == "$(printf 'prewarm\nmanifest\nsave')" ]]
for bad in empty malformed; do
  if run "$bad" 28 1; then
    echo "invalid size receipt must fail the save" >&2; exit 1
  fi
  [[ ! -s "$CALLS" ]]
done
if run 28 fail 1; then
  echo "post-prewarm size failure must fail the save" >&2; exit 1
fi
[[ "$(cat "$CALLS")" == prewarm ]]
# Explicit alternative Cargo directories must leave the ordinary checkout/cache owner alone.
for override_name in CARGO_BUILD_TARGET_DIR CARGO_BUILD_BUILD_DIR; do
  for override_value in "$TMP/external" "" target '{workspace-root}/target'; do
    export "$override_name=$override_value"
    run 26 28 1
    [[ ! -s "$CALLS" && -d "$TARGET/debug/incremental" ]]
    grep -q "$override_name does not name cmux-tui/target" "$TMP/out"
  done
  export "$override_name=$TARGET"
  run 26 28 1
  [[ "$(cat "$CALLS")" == "$(printf 'prewarm\nmanifest\nsave')" ]]
  unset "$override_name"
done
echo "cmux-tui-test-target: ok"
