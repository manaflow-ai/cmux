#!/usr/bin/env bash
# scripts/ci/cargo-target-delta.sh: the per-commit workspace delta on top of the R2 dependency entry.
# A real three-crate workspace (app depends on core; side depends on nothing). Every leg starts on a
# new runner: an empty target, a new checkout (every source dated now), the last leg's delta.
# Cargo's own Compiling/Fresh lines are the verdict:
# - no delta: every crate compiles, and the delta it packs makes the next leg compile nothing;
# - a leg that compiled nothing still packs everything it applied, so the leg after it is warm too;
# - a changed core: core and app recompile, side stays fresh, app prints the change;
# - pack without apply packs nothing;
# - a target linked to a pool tree (the darwin leg) packs through the link, and stays warm.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); git_fixture_trap_exit 'rm -rf "$TMP"'
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v cargo >/dev/null || fail "cargo is required"
export RUNNER_TEMP="$TMP/runner-temp"; mkdir -p "$RUNNER_TEMP"
# The fixture's target is ws/target; a runner's shared CARGO_TARGET_DIR would build elsewhere.
unset CARGO_TARGET_DIR

repo="$TMP/repo"
mkdir -p "$repo/scripts/ci" "$repo/ws/core/src" "$repo/ws/app/src" "$repo/ws/side/src"
cp "$ROOT/scripts/ci/cargo-target-delta.sh" "$repo/scripts/ci/"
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
git_fixture_init "$repo" && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm init

delta() { bash "$repo/scripts/ci/cargo-target-delta.sh" "$@" aarch64-apple-darwin; }
target="$repo/ws/target"; stamp="$RUNNER_TEMP/delta.stamp"; saved="$TMP/r2"; mkdir -p "$saved"
# A new runner: no target, every source dated now, the saved delta "restored from R2" into a scratch dir.
leg() {
  sleep 1.1; rm -rf "$target" "$TMP/restored" "$stamp" "$stamp.list"
  find "$repo/ws" -exec touch {} +
  if [[ -d "$saved/delta" ]]; then cp -a "$saved/delta" "$TMP/restored"; fi
  delta apply "$target" "$TMP/restored" "$stamp" > "$TMP/apply.log"
  (cd "$repo/ws" && CARGO_INCREMENTAL=0 cargo build --target-dir "$target" --offline -v 2>&1) > "$TMP/build.log"
  compiled=$(grep -cE '^ +Compiling ' "$TMP/build.log" || true)
  fresh=$(grep -cE '^ +Fresh ' "$TMP/build.log" || true)
  delta pack "$target" "$stamp" "$TMP/out" > "$TMP/pack.log"
  rm -rf "$saved/delta"; cp -a "$TMP/out" "$saved/delta"
}

leg
grep -q "miss" "$TMP/apply.log" || fail "no delta is a miss"
[[ $compiled == 3 ]] || fail "cold: 3 crates compile, got $compiled"
grep -q "cargo delta: packed" "$TMP/pack.log" || fail "pack reports its size"
[[ -f "$saved/delta/.cmux-testbox-source-mtimes.tsv" ]] || fail "the delta carries the source mtimes"

leg
grep -q "hit" "$TMP/apply.log" || fail "a saved delta is a hit"
[[ $compiled == 0 && $fresh == 3 ]] || fail "new runner, unchanged bytes: 0 compiled, 3 fresh; got $compiled/$fresh"
[[ ! -e "$TMP/restored" ]] || fail "apply removes the restored scratch copy"

# The leg that compiled nothing packed what it applied: the next one is warm as well.
leg
[[ $compiled == 0 && $fresh == 3 ]] || fail "a delta packed by a fresh leg stays warm; got $compiled/$fresh"

echo 'pub fn value() -> u32 { 2 }' > "$repo/ws/core/src/lib.rs"
git -C "$repo" -c user.name=t -c user.email=t@t commit -qam two
leg
grep -qE '^ +Compiling core ' "$TMP/build.log" || fail "the changed crate recompiles"
grep -qE '^ +Compiling app ' "$TMP/build.log" || fail "its dependent recompiles"
grep -qE '^ +Fresh side ' "$TMP/build.log" || fail "an unrelated crate stays fresh"
[[ $compiled == 2 ]] || fail "a changed core: 2 compiled, got $compiled"
[[ "$("$target/debug/app")" == 2 ]] || fail "the rebuilt app prints the change"
leg
[[ $compiled == 0 ]] || fail "after the change the delta is warm again, got $compiled"

# rustc's incremental cache hard-links a reused codegen unit into its new session directory with the
# old mtime: pack keeps it (by ctime), and leaves an incremental file nobody touched.
inc="$target/debug/incremental/crate-x"; mkdir -p "$inc/s-old" "$inc/s-other"
echo reused > "$inc/s-old/cgu.o"; echo idle > "$inc/s-other/cgu.o"
sleep 1.1; touch "$stamp"; : > "$stamp.list"
mkdir -p "$inc/s-new"; ln "$inc/s-old/cgu.o" "$inc/s-new/cgu.o"
delta pack "$target" "$stamp" "$TMP/out" > "$TMP/pack.log"
[[ -f "$TMP/out/debug/incremental/crate-x/s-new/cgu.o" ]] || fail "pack keeps a hard-linked incremental unit"
[[ ! -e "$TMP/out/debug/incremental/crate-x/s-other/cgu.o" ]] || fail "pack leaves an untouched incremental file"
rm -rf "$target/debug/incremental" "$TMP/out"

# rustc reads only the newest finalized session of a crate: pack drops the older ones, their locks and
# a session still being written, and keeps the newest session with its lock.
inc="$target/debug/incremental/crate-y"; mkdir -p "$inc"
sleep 1.1; touch "$stamp"; : > "$stamp.list"
for s in s-hokdublowg-0jjusmf-aaa s-hokef11wet-0p07b8k-bbb s-hokezzzzzz-1abcdef-working; do
  mkdir -p "$inc/$s"; echo unit > "$inc/$s/cgu.o"
done
: > "$inc/s-hokdublowg-0jjusmf.lock"; : > "$inc/s-hokef11wet-0p07b8k.lock"
delta pack "$target" "$stamp" "$TMP/out" > "$TMP/pack.log"
out_inc="$TMP/out/debug/incremental/crate-y"
[[ -f "$out_inc/s-hokef11wet-0p07b8k-bbb/cgu.o" && -f "$out_inc/s-hokef11wet-0p07b8k.lock" ]] \
  || fail "pack keeps the newest incremental session and its lock"
[[ ! -e "$out_inc/s-hokdublowg-0jjusmf-aaa" && ! -e "$out_inc/s-hokdublowg-0jjusmf.lock" ]] \
  || fail "pack drops an older incremental session and its lock"
[[ ! -e "$out_inc/s-hokezzzzzz-1abcdef-working" ]] || fail "pack drops a session still being written"
rm -rf "$target/debug/incremental" "$TMP/out"

rm -f "$stamp"
delta pack "$target" "$stamp" "$TMP/none" | grep -q "nothing packed" || fail "pack without apply packs nothing"
[[ ! -e "$TMP/none" ]] || fail "and writes no tree"
# The darwin pool leg: machine-channel-warm-target.sh restore moves the applied target into the
# runner slot's tree and links cmux-tui/target to it, so pack reads the delta through a link
# (job 140189679068 packed nothing: record had removed the tree behind the link).
pool="$TMP/pool/target"
pool_leg() {
  sleep 1.1; rm -rf "$target" "$TMP/restored" "$stamp" "$stamp.list" "$TMP/pool"
  find "$repo/ws" -exec touch {} +
  if [[ -d "$saved/delta" ]]; then cp -a "$saved/delta" "$TMP/restored"; fi
  delta apply "$target" "$TMP/restored" "$stamp" > "$TMP/apply.log"
  mkdir -p "$TMP/pool"; mv "$target" "$pool"; ln -s "$pool" "$target"
  (cd "$repo/ws" && CARGO_INCREMENTAL=0 cargo build --offline -v 2>&1) > "$TMP/build.log"
  compiled=$(grep -cE '^ +Compiling ' "$TMP/build.log" || true)
  delta pack "$target" "$stamp" "$TMP/out" > "$TMP/pack.log"
  rm -rf "$saved/delta"; cp -a "$TMP/out" "$saved/delta"
}
rm -rf "$saved/delta"
pool_leg
[[ $compiled == 3 ]] || fail "pool, cold: 3 crates compile, got $compiled"
grep -q "cargo delta: packed" "$TMP/pack.log" || fail "pool: pack reads the target through its link: $(cat "$TMP/pack.log")"
grep -qE '\(target [0-9.]+[KMG]' "$TMP/pack.log" || fail "pool: the target size is the linked tree's: $(cat "$TMP/pack.log")"
pool_leg
grep -q "hit" "$TMP/apply.log" || fail "pool: the linked leg's delta is a hit"
[[ $compiled == 0 ]] || fail "pool: the linked leg's delta is warm, got $compiled"
rm -rf "$TMP/pool"
delta pack "$target" "$stamp" "$TMP/none" | grep -q "a link to the missing $pool); nothing packed" \
  || fail "pool: a tree removed behind the link is named"
rm -f "$target"

# TRIPLE host (the cmux-next fast tier) keeps this machine's CPU: the delta records the real fingerprint.
rm -rf "$saved/delta"
delta() { bash "$repo/scripts/ci/cargo-target-delta.sh" "$@" host; }
leg
[[ $compiled == 3 ]] || fail "host, cold: 3 crates compile, got $compiled"
host_cpu=$(python3 -I -c 'import importlib.util,sys; s=importlib.util.spec_from_file_location("m", sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.cpu_fingerprint())' "$ROOT/scripts/blacksmith-testbox-source-mtimes.py")
[[ -n "$host_cpu" && "$(cat "$saved/delta/.cmux-testbox-cpu" 2>/dev/null)" == "$host_cpu" ]] || fail "host: the delta records this CPU"
leg
[[ $compiled == 0 && $fresh == 3 ]] || fail "host, same CPU: 0 compiled, 3 fresh; got $compiled/$fresh"

# CARGO_DELTA_UNITS: pack keeps an applied unit only when this run's builds used it. A feature flip moves side's
# hash; the old unit, still in the applied delta, used to ride along in every delta after it (the a0882faa25fd00a7
# clippy seed carried 13 hashes of each acpmux target, 83,833 files). With the run's JSON it is left out; the one
# side unit the build used stays, fresh or built, and the next leg is warm.
rm -rf "$saved/delta"
sed -i 's/^edition = "2021"$/edition = "2021"\n[features]\nextra = []/' "$repo/ws/side/Cargo.toml"
git -C "$repo" -c user.name=t -c user.email=t@t commit -qam features
units="$RUNNER_TEMP/units.jsonl"
# `cargo check`, as the seed's clippy runs: check mode names every unit's hashed output (a `cargo build` bin
# reports only its unhashed copy, so a list from one is not for this filter).
units_leg() { # <cargo check args...>: a leg whose check also writes Cargo's JSON to $units
  sleep 1.1; rm -rf "$target" "$TMP/restored" "$stamp" "$stamp.list"
  find "$repo/ws" -exec touch {} +
  if [[ -d "$saved/delta" ]]; then cp -a "$saved/delta" "$TMP/restored"; fi
  delta apply "$target" "$TMP/restored" "$stamp" > "$TMP/apply.log"
  (cd "$repo/ws" && CARGO_INCREMENTAL=0 cargo check --target-dir "$target" --offline -v --message-format=json "$@" \
    2> "$TMP/build.log" > "$units")
  compiled=$(grep -cE '^ +(Compiling|Checking) ' "$TMP/build.log" || true)
  CARGO_DELTA_UNITS="${UNITS_LIST-$units $TMP/absent.jsonl}" delta pack "$target" "$stamp" "$TMP/out" > "$TMP/pack.log" 2>&1
  rm -rf "$saved/delta"; cp -a "$TMP/out" "$saved/delta"
}
side_units() { find "$saved/delta" -path '*/.fingerprint/side-*' -maxdepth 4 -type d | wc -l; }
units_leg --features side/extra
[[ $compiled == 3 ]] || fail "units, cold: 3 crates compile, got $compiled"
[[ $(side_units) == 1 ]] || fail "units: one side unit after the first leg, got $(side_units)"
units_leg
grep -qE '^ +Checking side ' "$TMP/build.log" || fail "units: the feature flip rechecks side"
grep -q "left out [1-9][0-9]* applied files of 1 units it did not use" "$TMP/pack.log" \
  || fail "units: pack names the unit it left out: $(cat "$TMP/pack.log")"
[[ $(side_units) == 1 ]] || fail "units: the old side unit is left out, got $(side_units)"
units_leg
[[ $compiled == 0 ]] || fail "units: the filtered delta is warm, got $compiled"
grep -q "left out 0 applied files" "$TMP/pack.log" || fail "units: a fresh leg keeps every unit it used: $(cat "$TMP/pack.log")"
# Without a usable list every applied file stays (the other delta writers set none): the old side unit too.
units_leg --features side/extra
UNITS_LIST="" units_leg
grep -q "left out" "$TMP/pack.log" && fail "units: no list filters nothing: $(cat "$TMP/pack.log")"
[[ $(side_units) == 2 ]] || fail "units: no list keeps both side units, got $(side_units)"
echo "cargo-target-delta: ok"
