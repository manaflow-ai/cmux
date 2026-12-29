#!/usr/bin/env bash
# Exercise the canonical save helper without building Cargo or accessing R2.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d)
lock_pid=""
cleanup() {
  [[ -n "$lock_pid" ]] && kill "$lock_pid" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
repo="$TMP/repo"
mkdir -p "$repo/scripts/ci" "$repo/cmux-tui" "$TMP/bin"
cp "$ROOT/scripts/ci/cmux-tui-test-target.sh" "$repo/scripts/ci/"
touch "$repo/cmux-tui/rust-toolchain.toml" "$repo/scripts/ci/zig-tarballs.sha256"
export CALLS="$TMP/calls" TARGET="$repo/cmux-tui/target"
unset CARGO_BUILD_TARGET_DIR CARGO_BUILD_BUILD_DIR GITHUB_JOB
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
  [[ -z "${WITH_FAST_TEST:-}" ]] || mkdir -p "$TARGET/fast-test/deps"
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
# The base run's steps build in target/debug only. A target/fast-test it restored is not saved again; the daemon job's is.
WITH_FAST_TEST=1 run 26 28 1
[[ ! -e "$TARGET/fast-test" && -d "$TARGET/debug" ]] || { echo "the base run saved target/fast-test again" >&2; exit 1; }
[[ "$(cat "$CALLS")" == "$(printf 'prewarm\nmanifest\nsave')" ]]
WITH_FAST_TEST=1 GITHUB_JOB=cmux-next-daemon-tests run 26 28 1
[[ -d "$TARGET/fast-test/deps" ]] || { echo "the daemon job lost its own target/fast-test" >&2; exit 1; }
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

# Restore. The stub does what r2-cache.sh does: an archive in TMPDIR, an unpack beside the target, then a rename.
mkdir -p "$TMP/rt" "$TMP/dl"; export BOUNDS="$TMP/bounds"
cat > "$repo/scripts/ci/timeout.sh" <<'SH'
#!/bin/bash
while [[ "$1" == --* ]]; do shift; done
echo "bound $1" >> "$BOUNDS"
shift; exec "$@"
SH
cat > "$repo/scripts/ci/r2-cache.sh" <<'SH'
#!/bin/bash
dir="$2"; echo restore >> "$CALLS"
echo archive > "$TMPDIR/archive"
rm -rf "$dir".r2-restoring.*
mine="$(mktemp -d "$dir.r2-restoring.XXXXXX")"; mkdir -p "$mine/debug/.fingerprint/acpmux-1" "$mine/fast-test/deps"
[[ -z "${STUB_CUT:-}" ]] || exit 124
[[ -z "${STUB_SLEEP:-}" ]] || sleep "$STUB_SLEEP"
[[ -d "$mine/debug" ]] || { echo "another restore deleted this unpack"; exit 1; }
rm -rf "$dir"; mv "$mine" "$dir"; rm -f "$TMPDIR/archive"
SH
restore() { # <run id>
  env -u CARGO_TARGET_DIR GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux GITHUB_RUN_ID="$1" RUNNER_TEMP="$TMP/rt" \
    TMPDIR="$TMP/dl" CMUX_TUI_TEST_TARGET_MIN_FREE_GIB=0 bash "$repo/scripts/ci/cmux-tui-test-target.sh" restore 2>&1
}
# A restore keeps only the profile its job builds with, including when a source manifest is present.
rm -rf "$TARGET"; : > "$CALLS"; restore 0 > /dev/null
[[ -d "$TARGET/debug/.fingerprint/acpmux-1" && ! -e "$TARGET/fast-test" ]] || { echo "a restore kept target/fast-test, which no step of this job reads" >&2; exit 1; }
# Warm restore hit skips environment/key computation altogether (no git rev-parse / compiler probes).
mkdir -p "$TMP/no-probe-bin"
printf '#!/bin/bash\necho cc-probed >> "$CALLS"\nexit 0\n' > "$TMP/no-probe-bin/cc"
chmod +x "$TMP/no-probe-bin/cc"
: > "$CALLS"
PATH="$TMP/no-probe-bin:$TMP/bin:$PATH" restore 0 > "$TMP/warm_out"
grep -q 'already holds a workspace build' "$TMP/warm_out"
[[ ! -s "$CALLS" ]] || { echo "warm restore unexpectedly ran key probes: $(cat "$CALLS")" >&2; exit 1; }
rm -rf "$TARGET"; GITHUB_JOB=cmux-next-daemon-tests restore 0 > /dev/null
[[ -d "$TARGET/fast-test/deps" ]] || { echo "the daemon job's restore lost target/fast-test" >&2; exit 1; }
nothing_left() {
  [[ -z "$(ls -A "$TMP/dl")" ]] || { echo "an archive stayed: $(ls "$TMP/dl")" >&2; exit 1; }
  ! compgen -G "$TARGET.r2-restoring.*" || { echo "a partial unpack stayed" >&2; exit 1; }
}
if command -v flock >/dev/null 2>&1; then
  # Four steps at once: one download, and every step has the build.
  rm -rf "$TARGET"; : > "$CALLS"
  for i in 1 2 3 4; do STUB_SLEEP=0.25 restore 1 > "$TMP/r$i" & done; wait
  [[ "$(cat "$CALLS")" == restore ]] || { echo "restored $(wc -l < "$CALLS") times" >&2; cat "$TMP"/r[1-4] >&2; exit 1; }
  [[ -d "$TARGET/debug/.fingerprint/acpmux-1" && "$(cat "$TMP"/r[1-4] | grep -c 'already holds a workspace build')" == 3 ]]
  nothing_left
  # A cut one leaves nothing, and the job's next step does not wait for the same cut again. Another run tries again.
  rm -rf "$TARGET"; : > "$CALLS"
  STUB_CUT=1 restore 2 | grep -q 'ended with status 124'
  nothing_left; [[ ! -e "$TARGET" ]]
  restore 2 | grep -q 'earlier restore of this job was cut'
  [[ "$(cat "$CALLS")" == restore ]]
  restore 3 > /dev/null; [[ -d "$TARGET/debug/.fingerprint/acpmux-1" ]]
  # A step that ends soon neither waits for the lock past half its time nor starts a restore it would be killed in.
  rm -rf "$TARGET"; : > "$CALLS"
  lock="$(ls "$TMP"/rt/cmux-tui-target-*.lock)"
  ( flock -x 9; exec sleep 8 ) 9>"$lock" & lock_pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    flock -n "$lock" true 2>/dev/null || break
    sleep 0.05
  done
  began=$SECONDS
  CI_STEP_DEADLINE=$(($(date +%s) + 6)) restore 4 | grep -q 'another step still restores after [23] s'
  ((SECONDS - began < 6))
  kill "$lock_pid" 2>/dev/null || true; wait "$lock_pid" 2>/dev/null || true; lock_pid=""
  CI_STEP_DEADLINE=$(($(date +%s) + 40)) restore 4 | grep -q 'nothing restored'
  [[ ! -s "$CALLS" ]]; nothing_left
  # A 300 s step's restore ends before the step does; its cut does not keep a longer step from trying.
  : > "$BOUNDS"
  CI_STEP_DEADLINE=$(($(date +%s) + 300)) STUB_CUT=1 restore 5 | grep -q 'ended with status 124'
  grep -qE '^bound 2(79|80)$' "$BOUNDS"
  CI_STEP_DEADLINE=$(($(date +%s) + 2400)) restore 5 > /dev/null; [[ -d "$TARGET/debug/.fingerprint/acpmux-1" ]]
  grep -q '^bound 420$' "$BOUNDS"
fi
echo "cmux-tui-test-target: ok"
