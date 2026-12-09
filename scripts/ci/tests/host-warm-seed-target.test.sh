#!/usr/bin/env bash
# scripts/ci/host-warm-seed-target.sh: a host's seed target, cloned per job. A real three-crate workspace
# (app depends on core; side depends on nothing) is built by one runner, "checked out again" (every source
# gets a new mtime) and built by another; Cargo's own Compiling/Fresh lines are the verdict:
# - a second runner of the host clones the first one's seed: nothing recompiles, and its tree is its own;
# - a changed core: core and its dependent app recompile, side stays fresh, and app prints the change;
# - a job that never recorded (cancelled) costs nothing: the next clone is the seed again;
# - a fresh seed is not replaced by a pull request's tree, a base branch run replaces it;
# - another Cargo.lock clones the nearest seed; old seeds and abandoned clones are evicted;
# - a volume that cannot clone: a ::warning:: line, no copy, a cold build; with CMUX_RUST_WARM_IN_PLACE=1,
#   one tree per runner kept in place;
# - not an owned runner: nothing linked.
# The clone cases need a filesystem that reflinks: CMUX_RUST_WARM_TEST_ROOT names a folder on one (an owned
# host's volume), else /cache/cmux-ci/rust-warm and the temp folder are tried, else they are skipped by name.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); WARM=""
git_fixture_trap_exit 'rm -rf "$TMP" ${WARM:+"$WARM"}'
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v cargo >/dev/null || fail "cargo is required"

repo="$TMP/repo"
mkdir -p "$repo/scripts/ci" "$repo/ws/core/src" "$repo/ws/app/src" "$repo/ws/side/src" "$TMP/home"
cp "$ROOT/scripts/ci/host-warm-seed-target.sh" "$repo/scripts/ci/"
cp "$ROOT/scripts/blacksmith-testbox-source-mtimes.py" "$repo/scripts/"
cat > "$repo/ws/Cargo.toml" <<'TOML'
[workspace]
members = ["core", "app", "side"]
resolver = "2"
TOML
printf '[package]\nname = "core"\nversion = "0.1.0"\nedition = "2021"\n' > "$repo/ws/core/Cargo.toml"
printf '[package]\nname = "side"\nversion = "0.1.0"\nedition = "2021"\n' > "$repo/ws/side/Cargo.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\ncore = { path = "../core" }\n' \
  > "$repo/ws/app/Cargo.toml"
echo 'pub fn value() -> u32 { 1 }' > "$repo/ws/core/src/lib.rs"
echo 'pub fn side() -> u32 { 7 }' > "$repo/ws/side/src/lib.rs"
echo 'fn main() { println!("{}", core::value()); }' > "$repo/ws/app/src/main.rs"
printf 'target\n' > "$repo/ws/.gitignore"
(cd "$repo/ws" && cargo generate-lockfile --offline 2>/dev/null)
git_fixture_init "$repo" && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm init

seed() {
  : > "$TMP/out"
  [[ "$1" != restore ]] || JOB=$((${JOB:-0} + 1))  # each restore is another job
  env -u CARGO_TARGET_DIR GITHUB_RUN_ID="$JOB" RUNNER_NAME="${RUNNER:-host-1-2}" RUNNER_ENVIRONMENT="${RUNNER_ENV:-self-hosted}" HOME="$TMP/home" \
    GITHUB_OUTPUT="$TMP/out" CMUX_RUST_WARM_ROOT="$WARM_ROOT" CMUX_RUST_WARM_MIN_FREE_GIB=0 \
    ${BASE:+HOST_WARM_SEED_BASE="$BASE"} ${KEPT:+CMUX_RUST_WARM_SEEDS_KEPT="$KEPT"} ${IN_PLACE:+CMUX_RUST_WARM_IN_PLACE="$IN_PLACE"} ${TARGET_ENV:+CARGO_TARGET_DIR="$TARGET_ENV"} \
    bash "$repo/scripts/ci/host-warm-seed-target.sh" "$@" unit ws
}
restore() { seed restore > "$TMP/restore.log" 2>&1; TREE=$(readlink "$repo/ws/target" 2>/dev/null || true); }
build() {
  # CARGO_SHARED_TARGET=0: a lane host whose cargo is a shim that moves builds to a shared target leaves this one alone.
  (cd "$repo/ws" && CARGO_SHARED_TARGET=0 CARGO_INCREMENTAL=0 cargo build --offline -v 2>&1) > "$TMP/build.log"
  compiled=$(grep -cE '^ +Compiling ' "$TMP/build.log" || true)
  fresh=$(grep -cE '^ +Fresh ' "$TMP/build.log" || true)
}
# A fresh checkout: the same path, every file and directory dated now, and no target (the runner wiped it).
checkout_again() { rm -rf "$repo/ws/target"; sleep 1.1; find "$repo/ws" -exec touch {} +; }
seeds() { find "$WARM_ROOT/unit" -mindepth 2 -maxdepth 2 -name 'seed-*' | wc -l | tr -d ' '; }
jobs_left() { find "$WARM_ROOT/unit" -mindepth 2 -maxdepth 2 -name 'job-*' | wc -l | tr -d ' '; }

reflinks() { local a="$1/.p" ok=1; head -c 4096 /dev/zero > "$a" && cp --reflink=always "$a" "$a.b" 2>/dev/null && ok=0; rm -f "$a" "$a.b"; return $ok; }
for candidate in "${CMUX_RUST_WARM_TEST_ROOT:-}" /cache/cmux-ci/rust-warm "$TMP"; do
  [[ -n "$candidate" && -d "$candidate" && -w "$candidate" ]] && reflinks "$candidate" || continue
  WARM=$(mktemp -d "$candidate/warm-seed-test.XXXXXX"); break
done

if [[ -n "$WARM" ]]; then
  WARM_ROOT="$WARM"
  restore
  grep -q "miss (no seed" "$TMP/restore.log" || fail "an empty volume is a miss: $(cat "$TMP/restore.log")"
  [[ "$TREE" == "$WARM"/unit/*/job-host-1-2 ]] || fail "the job's clone is on the volume, got $TREE"
  grep -qx "linked=true" "$TMP/out" && grep -qx "seed=miss" "$TMP/out" || fail "restore says what it linked"
  build; [[ $compiled == 3 ]] || fail "cold: 3 crates compile, got $compiled"
  seed record | grep -q "no seed for this Cargo.lock yet" || fail "the first tree becomes the seed"
  [[ $(seeds) == 1 && $(jobs_left) == 0 && ! -e "$repo/ws/target" ]] || fail "one seed, no clone, no link left"

  # Another runner of the host: its own clone, and nothing to compile.
  checkout_again; RUNNER=host-1-3 restore
  grep -q "hit: cloned" "$TMP/restore.log" || fail "a second runner clones the seed: $(cat "$TMP/restore.log")"
  [[ "$TREE" == "$WARM"/unit/*/job-host-1-3 ]] || fail "each runner has its own clone, got $TREE"
  build; [[ $compiled == 0 && $fresh == 3 ]] || fail "another runner, unchanged bytes: 0 compiled, 3 fresh; got $compiled/$fresh"
  # While it runs, a third job clones too: two trees, one seed.
  [[ $(jobs_left) == 1 ]] || fail "one live clone"
  RUNNER=host-1-3 seed record | grep -q "this job's clone is removed" || fail "a fresh seed is kept"
  [[ $(seeds) == 1 && $(jobs_left) == 0 ]] || fail "a pull request's tree does not replace a fresh seed"

  # A changed core, on a base branch run: it rebuilds what changed and becomes the seed.
  checkout_again; echo 'pub fn value() -> u32 { 2 }' > "$repo/ws/core/src/lib.rs"; restore
  build
  grep -qE '^ +Compiling core ' "$TMP/build.log" || fail "the changed crate recompiles"
  grep -qE '^ +Compiling app ' "$TMP/build.log" || fail "its dependent recompiles"
  grep -qE '^ +Fresh side ' "$TMP/build.log" || fail "an unrelated crate stays fresh"
  [[ $compiled == 2 && "$("$repo/ws/target/debug/app")" == 2 ]] || fail "a changed core: 2 compiled and the app prints 2"
  BASE=true seed record | grep -q "a base branch run" || fail "a base branch run replaces the seed"
  [[ $(seeds) == 1 ]] || fail "still one seed"

  # A job that changed its clone and never recorded (cancelled): the seed is untouched.
  checkout_again; RUNNER=host-1-3 restore
  echo 'pub fn value() -> u32 { 3 }' > "$repo/ws/core/src/lib.rs"; build
  echo 'pub fn value() -> u32 { 2 }' > "$repo/ws/core/src/lib.rs"
  checkout_again; RUNNER=host-1-3 restore
  grep -q "hit: cloned" "$TMP/restore.log" || fail "after a cancelled job the next one clones the seed again"
  build; [[ $compiled == 0 && "$("$repo/ws/target/debug/app")" == 2 ]] || fail "and builds nothing: got $compiled"
  RUNNER=host-1-3 seed record > /dev/null

  # Another Cargo.lock: the nearest seed is cloned, and its tree becomes that lockfile's seed.
  checkout_again; echo '# another lockfile' >> "$repo/ws/Cargo.lock"; restore
  grep -q "near: cloned" "$TMP/restore.log" || fail "another Cargo.lock clones the nearest seed: $(cat "$TMP/restore.log")"
  grep -qx "seed=near" "$TMP/out" || fail "and says so"
  # (No build here: cargo would write the lockfile back without the comment.)
  [[ -x "$repo/ws/target/debug/app" ]] || fail "the nearest seed's build is in the clone"
  seed record | grep -q "no seed for this Cargo.lock yet" || fail "its tree becomes that lockfile's seed"
  [[ $(seeds) == 2 ]] || fail "two lockfiles, two seeds"
  # Only the most recently used seeds stay, and a clone nobody wrote for hours goes.
  abandoned="$(dirname "$TREE")/job-gone-9"; mkdir -p "$abandoned"; touch -d '10 hours ago' "$abandoned"
  checkout_again; KEPT=1 restore
  [[ $(seeds) == 1 && ! -e "$abandoned" ]] || fail "eviction keeps one seed and no abandoned clone"
  seed record > /dev/null

  # A second tree in one job replays nothing: its manifest would backdate a source the first tree must rebuild.
  checkout_again; restore
  grep -q "hit: cloned" "$TMP/restore.log" || fail "the job's first tree replays its seed: $(cat "$TMP/restore.log")"
  rm -f "$repo/ws/target"; JOB=$((JOB - 1)); restore  # the same job again
  grep -q "another warm tree was already replayed" "$TMP/restore.log" || fail "a second replay in one job is refused: $(cat "$TMP/restore.log")"
  seed record > /dev/null

  # A job that set its own CARGO_TARGET_DIR is left alone.
  checkout_again; TARGET_ENV="$TMP/elsewhere" restore
  [[ -z "$TREE" && ! -s "$TMP/out" ]] || fail "a job with its own CARGO_TARGET_DIR gets no link"
  echo "host-warm-seed-target: clone cases ok on $(findmnt -no FSTYPE --target "$WARM" 2>/dev/null || echo a reflink filesystem)"
else
  echo "host-warm-seed-target: SKIPPED the clone cases (no reflink filesystem; set CMUX_RUST_WARM_TEST_ROOT)"
fi

# A volume that cannot clone (tmpfs): said out loud, nothing copied, a cold build in the workspace.
if [[ -d /dev/shm && -w /dev/shm ]] && ! reflinks /dev/shm; then
  WARM_ROOT=$(mktemp -d /dev/shm/warm-seed-test.XXXXXX)
  rm -rf "$repo/ws/target"; echo 'pub fn value() -> u32 { 1 }' > "$repo/ws/core/src/lib.rs"
  restore
  grep -q "::warning title=warm target not cloned::" "$TMP/restore.log" || fail "a volume that cannot clone warns: $(cat "$TMP/restore.log")"
  [[ -z "$TREE" && ! -s "$TMP/out" && -z "$(ls -A "$WARM_ROOT")" && ! -e "$TMP/home/.cache" ]] || fail "by default nothing is linked, copied or kept"
  # With the in-place tree asked for: one tree per runner under HOME.
  export IN_PLACE=1
  restore
  grep -q "::warning title=warm target not cloned::" "$TMP/restore.log" || fail "the in-place tree still warns: $(cat "$TMP/restore.log")"
  [[ "$TREE" == "$TMP/home/.cache/cmux-next-ci/warm-seed/unit/"*/tree ]] || fail "the fallback tree is under HOME, got $TREE"
  [[ -z "$(ls -A "$WARM_ROOT")" ]] || fail "nothing is copied onto a volume that cannot clone"
  build; [[ $compiled == 3 ]] || fail "fallback cold: 3 crates compile, got $compiled"
  seed record | grep -q "in place" || fail "the fallback tree records in place"
  checkout_again; restore
  grep -q "hit (in place)" "$TMP/restore.log" || fail "a recorded in-place tree is a hit"
  build; [[ $compiled == 0 && $fresh == 3 ]] || fail "fallback, unchanged bytes: 0 compiled, 3 fresh; got $compiled/$fresh"
  # Never recorded: the next job trusts no workspace crate.
  checkout_again; restore
  grep -q "miss (no recorded build" "$TMP/restore.log" || fail "an unrecorded in-place job leaves no manifest"
  build; [[ $compiled == 3 ]] || fail "after an unrecorded job every workspace crate rebuilds, got $compiled"
  rm -rf "$WARM_ROOT"; unset IN_PLACE
fi

# No volume at all: a cold build, without the warning; the in-place tree only when asked for.
WARM_ROOT="$TMP/no-such-volume"; rm -rf "$repo/ws/target" "$TMP/home/.cache"; restore
grep -q "no warm-target volume" "$TMP/restore.log" && ! grep -q "::warning" "$TMP/restore.log" || fail "a host with no volume says so quietly"
[[ -z "$TREE" && ! -s "$TMP/out" && ! -e "$TMP/home/.cache" ]] || fail "no volume: nothing is linked or kept"
IN_PLACE=1 restore
[[ "$TREE" == "$TMP/home/.cache/cmux-next-ci/warm-seed/unit/"*/tree ]] || fail "no volume, in place asked for: the tree is under HOME, got $TREE"

# Anywhere else: nothing linked, nothing recorded.
rm -rf "$repo/ws/target"; RUNNER_ENV=github-hosted restore
[[ -z "$TREE" && ! -s "$TMP/out" ]] || fail "a hosted runner gets no warm target"
RUNNER_ENV=github-hosted seed record | grep -q "nothing to record" || fail "a hosted runner records nothing"
echo "host-warm-seed-target: ok"
