#!/usr/bin/env bash
# Exercise the canonical save helper without building Cargo or accessing R2.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
repo="$TMP/repo"
mkdir -p "$repo/scripts/ci" "$repo/cmux-tui" "$TMP/bin"
cp "$ROOT/scripts/ci/cmux-tui-test-target.sh" "$repo/scripts/ci/"
cp -R "$ROOT/scripts/ci/lib" "$repo/scripts/ci/lib"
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
  mkdir -p "$TARGET/debug/incremental" "$TARGET/${BUILD_IN:-fast-test}/.fingerprint/${UNIT:-acpmux-0123456789abcdef}"
  [[ -z "${ALONE:-}" ]] || rm -rf "$TARGET/debug"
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
# A gate build that started without a cache has only the gate's profile folder: it is saved, and a restore keeps it.
source "$ROOT/scripts/ci/lib/cmux-next-gate-cargo.sh"
ALONE=1 BUILD_IN="$cmux_next_gate_profile" run 26 28 1
[[ "$(cat "$CALLS")" == "$(printf 'prewarm\nmanifest\nsave')" ]] || { echo "a build under $cmux_next_gate_profile alone was not saved"; exit 1; }
rm -rf "$TARGET"; mkdir -p "$TARGET/$cmux_next_gate_profile/.fingerprint/acpmux-0"
GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux CARGO_TARGET_DIR= PATH="$TMP/bin:$PATH" \
  bash "$repo/scripts/ci/cmux-tui-test-target.sh" restore > "$TMP/out"
grep -q 'already holds a workspace build' "$TMP/out"
# A save without the gate's build takes the hour from one that has it (three of four saves, 2026-12-24 and 25): neither a
# debug build alone nor the gate's third-party output alone is saved, and nothing is built for it.
for refused in "debug acpmux-0123456789abcdef" "$cmux_next_gate_profile serde-0123456789abcdef"; do
  export BUILD_IN="${refused% *}" UNIT="${refused#* }"
  run 26 28 1
  [[ ! -s "$CALLS" ]] || { echo "saved without the gate's build ($refused)"; cat "$CALLS"; exit 1; }
  grep -q 'save_refused_no_gate_build=1' "$TMP/out"
done
unset BUILD_IN UNIT
# A restore asks only for saves that hold that build: the key names the profile, so an older save without it is no match.
cat > "$repo/scripts/ci/timeout.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$CALLS"
SH
rm -rf "$TARGET"; : > "$CALLS"
GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux CARGO_TARGET_DIR= PATH="$TMP/bin:$PATH" CMUX_TUI_TEST_TARGET_MIN_FREE_GIB=0 \
  bash "$repo/scripts/ci/cmux-tui-test-target.sh" restore > "$TMP/out"
[[ "$(grep -oE "cmux-next-daemon-tests-cargo-v2-$cmux_next_gate_profile-[0-9a-f]{16}-" "$CALLS" | wc -l | tr -d ' ')" == 2 ]] \
  || { echo "the restore's key and prefix do not name the gate's profile"; cat "$CALLS"; exit 1; }
# After a restore the tests say how many crates cargo still compiled, and warn over the bound: a hit that is not read
# looked like any other hit for four days (541 to 777 crates compiled after one).
cat > "$repo/scripts/ci/timeout.sh" <<'SH'
#!/bin/bash
[[ "$*" == *"r2-cache.sh restore"* ]] || exit 2
[[ -z "${STUB_HIT:-}" ]] || mkdir -p "$TARGET/fast-test/.fingerprint/acpmux-0123456789abcdef"
SH
restore() { GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux CARGO_TARGET_DIR= PATH="$TMP/bin:$PATH" \
  CMUX_TUI_TEST_TARGET_MIN_FREE_GIB=0 bash "$repo/scripts/ci/cmux-tui-test-target.sh" restore > "$TMP/out"; }
crates() { local i; : > "$TMP/log"; for ((i = 0; i < $1; i++)); do echo "   Compiling crate$i v1.0.$i" >> "$TMP/log"; done; echo "   Compiling crate0 v1.0.0" >> "$TMP/log"
  GITHUB_STEP_SUMMARY="$TMP/summary" cmux_next_report_compiled "$TMP/log" "$TARGET" "gate, attempt 1" > "$TMP/out"; }
rm -rf "$TARGET"; STUB_HIT=1 restore; crates 100
grep -q '^cmux-tui-test-target-metric: compiled_after_hit=100 gate, attempt 1' "$TMP/out"
! grep -q '^::warning' "$TMP/out" || { echo "100 crates after a hit must not warn"; exit 1; }
crates 101
grep -q '^cmux-tui-test-target-metric: compiled_after_hit=101 ' "$TMP/out"
grep -q '^::warning title=cmux-tui saved build hardly used::' "$TMP/out" || { echo "101 crates after a hit must warn"; cat "$TMP/out"; exit 1; }
grep -q 'compiled 101 crates' "$TMP/summary"
rm -rf "$TARGET"; restore; mkdir -p "$TARGET"; crates 777
grep -q '^cmux-tui-test-target-metric: compiled_cold=777 ' "$TMP/out"
! grep -q '^::warning' "$TMP/out" || { echo "a cold build must not warn"; exit 1; }
echo "cmux-tui-test-target: ok"
