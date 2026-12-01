#!/usr/bin/env bash
# A Cargo target cloned for this job from a seed the host keeps, on an owned Linux runner whose host has a
# warm-target volume that clones files instantly (reflink: XFS reflink=1 or btrfs).
#
# usage: scripts/ci/host-warm-seed-target.sh restore|record NAME [WORKSPACE]
#   (from anywhere, after the pinned Rust is set up; NAME names the job's tree, WORKSPACE is the folder that
#   holds Cargo.lock and target/, default cmux-tui)
#
# Why: the Linux Rust jobs of cmux-tui.yml and rust-workspaces.yml restored a Swatinem/rust-cache entry that
# only a base-branch run may save, and nothing runs them there, so every run printed "No cache found" in under
# a second and compiled the workspace from nothing: 2026-11-28 to 12-01, restore 1 s on 51 of 51 Linux jobs,
# then optchat-chief 23.8 min, valgrind 28.3 min, MSRV 11.5 min and lint 8.7 min of compile (p50).
# scripts/ci/pool-warm-target.sh keeps one tree per runner, in place: each runner warms alone, the tree is
# whatever the last branch left, and a cancelled job leaves it untrusted.
#
# Here the host keeps seeds, shared by its runners (every runner checks out at the same path, so one runner's
# build is fresh on another), and each job builds in its own clone:
#   ROOT/NAME/<environment>/seed-<Cargo.lock hash>   a finished job's tree and the source manifest it was built from
#   ROOT/NAME/<environment>/job-<runner name>        this job's clone, linked as WORKSPACE/target
# ROOT is CMUX_RUST_WARM_ROOT, default /cache/cmux-ci/rust-warm. The environment is what Cargo's fingerprints
# do not see (toolchain, host, C compiler, zig) and the workspace path.
#
# restore: clones the seed of this Cargo.lock, else the newest seed of the environment (Cargo rebuilds the
# crates the lockfile changed), with `cp --reflink=always`: no bytes copied, and two jobs never share a target.
# Then every source whose bytes equal the ones the seed was built from gets its recorded mtime back
# (scripts/blacksmith-testbox-source-mtimes.py); a changed, added or unrecorded file keeps its fresh mtime, so
# Cargo rebuilds what it feeds. No seed: an empty tree, a cold build that becomes the seed.
#
# record (after the cargo steps, success or failure, never on cancel): the job's tree becomes the seed (a
# rename, no copy) when the run is on a base branch (HOST_WARM_SEED_BASE=true), when this Cargo.lock has no
# seed, or when the seed is older than CMUX_RUST_WARM_SEED_REFRESH_MIN (120). Otherwise the clone is removed.
#
# The clone check: a 4 KiB probe is cloned in ROOT first. If that fails (ext4, a volume that was not mounted),
# nothing is copied: the script says so in a ::warning:: line and the job builds cold in WORKSPACE/target, as
# it did before. A host with no volume at ROOT builds cold too, with a plain line. It never falls back to a
# full copy.
#
# CMUX_RUST_WARM_IN_PLACE=1 gives such a host one tree per runner instead, kept in place under HOME
# (~/.cache/cmux-next-ci/warm-seed/NAME/<environment>/tree, as pool-warm-target.sh keeps one): its manifest is
# consumed at restore, so a job that never records leaves a tree the next one rebuilds the workspace crates
# in, and a tree over CMUX_RUST_WARM_TREE_MAX_GIB (24) starts over cold. Off by default: the tree stays on the
# runner's own disk after the job, one per NAME, and a pool VM's shared disk has no room to spare (the first
# run with it on ended one job on "No space left on device").
#
# Eviction, on every restore: a job clone not written for CMUX_RUST_WARM_JOB_MAX_HOURS (6) is an abandoned
# one and goes; a seed not cloned for CMUX_RUST_WARM_SEED_MAX_DAYS (3) goes; an environment keeps its
# CMUX_RUST_WARM_SEEDS_KEPT (2) most recently used seeds; under CMUX_RUST_WARM_MIN_FREE_GIB (60) free the
# least recently used seeds of every tree go until there is room, and with none left the job builds cold in
# WORKSPACE/target as before.
#
# Anywhere but an owned Linux runner both commands do nothing.
#
# Trust: as pool-warm-target.sh. These are test and lint trees on runners that only run this repository's own
# branches; no job that ships an artifact reads them.
set -euo pipefail

if (($# != 2 && $# != 3)) || [[ "$1" != restore && "$1" != record ]]; then
  echo "usage: $0 restore|record NAME [WORKSPACE]" >&2
  exit 2
fi
command=$1 name=$2 workspace=${3:-cmux-tui}
[[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "invalid name: $name" >&2; exit 2; }
[[ "$workspace" != /* && "$workspace" != *..* ]] || { echo "invalid workspace: $workspace" >&2; exit 2; }

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mtimes="$repo/scripts/blacksmith-testbox-source-mtimes.py"
manifest_name=.cmux-testbox-source-mtimes.tsv
root="${CMUX_RUST_WARM_ROOT:-/cache/cmux-ci/rust-warm}"
refresh_min="${CMUX_RUST_WARM_SEED_REFRESH_MIN:-120}"
job_max_hours="${CMUX_RUST_WARM_JOB_MAX_HOURS:-6}"
seed_max_days="${CMUX_RUST_WARM_SEED_MAX_DAYS:-3}"
seeds_kept="${CMUX_RUST_WARM_SEEDS_KEPT:-2}"
min_free_gib="${CMUX_RUST_WARM_MIN_FREE_GIB:-60}"
tree_max_gib="${CMUX_RUST_WARM_TREE_MAX_GIB:-24}"
for n in "$tree_max_gib" "$refresh_min" "$job_max_hours" "$seed_max_days" "$seeds_kept" "$min_free_gib"; do
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "the bounds must be whole numbers" >&2; exit 2; }
done
say() { echo "host warm seed: $*"; }
link="$repo/$workspace/target"

owned_runner() {
  [[ "$(uname -s)" == Linux && "${RUNNER_ENVIRONMENT:-}" == self-hosted && -n "${RUNNER_NAME:-}" ]]
}
# 0: a clone works in $1. 1: it does not. 2: the probe could not be written (nothing is known).
clones() {
  local a="$1/.reflink-probe.$$" b="$1/.reflink-probe.$$.b" rc=0
  { head -c 4096 /dev/zero > "$a"; } 2>/dev/null || { rm -f -- "$a"; return 2; }
  cp --reflink=always -- "$a" "$b" 2>/dev/null || rc=1
  rm -f -- "$a" "$b"
  return $rc
}
free_gib() { df -Pk "$1" | awk 'NR == 2 { printf "%d", $4 / 1048576 }'; }
age_min() { echo $(( ($(date +%s) - $(stat -c %Y "$1")) / 60 )); }
in_place_base() { printf '%s\n' "${HOME:?}/.cache/cmux-next-ci/warm-seed/$name"; }
# Replay the manifest of the build a tree holds, and consume it: nothing changed is ever backdated.
replay() {
  local manifest="$1/$manifest_name" consumed="$1/$manifest_name.consumed"
  rm -f -- "$consumed"
  [[ -f "$manifest" && ! -L "$manifest" ]] || { rm -f -- "$manifest"; return 1; }
  # One replay a job: a second tree's manifest would give a source the mtime of another build, older than the
  # first tree's output, and the first tree would take a changed file for a fresh one.
  local job_id="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-${GITHUB_JOB:-$PPID}" marker
  marker="$(git -C "$repo" rev-parse --absolute-git-dir 2>/dev/null || echo "$repo")/cmux-warm-seed-replayed"
  if [[ "$(cat "$marker" 2>/dev/null)" == "$job_id" ]]; then
    say "another warm tree was already replayed in this checkout; this one gets no mtimes back and rebuilds the workspace crates"
    rm -f -- "$manifest"
    return 1
  fi
  printf '%s\n' "$job_id" > "$marker"
  mv -- "$manifest" "$consumed"
  python3 -I "$mtimes" restore "$repo" "$consumed"
  rm -f -- "$consumed"
}
# Cargo sees WORKSPACE/target, the same path on every runner of the host; the tree sits behind it.
link_tree() {
  local tree="$1" outcome="$2"
  if [[ -L "$link" ]]; then rm -f -- "$link"; fi
  if [[ -d "$link" ]]; then
    if [[ -n "$(ls -A "$link")" ]]; then
      say "$workspace/target already holds a build; kept, nothing linked"
      return 1
    fi
    rmdir -- "$link"
  fi
  ln -s -- "$tree" "$link"
  echo "linked=true" >> "${GITHUB_OUTPUT:-/dev/null}"
  echo "seed=$outcome" >> "${GITHUB_OUTPUT:-/dev/null}"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '### Rust warm target\n\n- tree: `%s`\n- seed: `%s`\n- runner: `%s`\n' "$name" "$outcome" "$RUNNER_NAME" >> "$GITHUB_STEP_SUMMARY"
  fi
}
in_place() {
  if [[ "${CMUX_RUST_WARM_IN_PLACE:-}" != 1 ]]; then
    say "cold build in $workspace/target"
    return 0
  fi
  local base tree previous outcome=miss
  base="$(in_place_base)"
  tree="$base/$(environment)/tree"
  mkdir -p "$base"
  for previous in "$base"/*; do
    [[ "$previous" != "$(dirname "$tree")" && -d "$previous" && ! -L "$previous" ]] || continue
    say "removing another environment's tree $previous"
    rm -rf -- "$previous"
  done
  if (($(free_gib "$base") < min_free_gib)); then
    say "miss ($(free_gib "$base") GiB free under HOME, under $min_free_gib); removing the tree, cold build in $workspace/target"
    rm -rf -- "$tree"
    return 0
  fi
  if [[ -d "$tree" ]] && (($(du -sxk "$tree" | cut -f1) > tree_max_gib * 1024 * 1024)); then
    say "the kept tree is over $tree_max_gib GiB; starting it over cold"
    rm -rf -- "$tree"
  fi
  mkdir -p "$tree"
  if replay "$tree"; then
    outcome=hit
    say "hit (in place): $(du -sxh "$tree" | cut -f1), built from $(head -c 40 "$tree/.warm-source" 2>/dev/null | tr -cd '0-9a-f')"
  else
    say "miss (no recorded build in $tree); the third-party crates it holds stay, workspace crates rebuild"
  fi
  link_tree "$tree" "$outcome" || true
}

environment() {
  { (cd "$repo/$workspace" && { rustc -vV 2>/dev/null || echo no-rustc; cargo -V 2>/dev/null || echo no-cargo; })
    cat "$repo/cmux-tui/rust-toolchain.toml" "$repo/$workspace/rust-toolchain.toml" 2>/dev/null || true
    uname -m; clang --version 2>/dev/null | head -n 1 || true; "${CMUX_ZIG:-zig}" version 2>/dev/null || true
    grep -E '^(ID|VERSION_ID)=' /etc/os-release 2>/dev/null || true
    echo "$link"; } | sha256sum | cut -c1-16
}
lock_key() {
  if [[ -f "$repo/$workspace/Cargo.lock" ]]; then sha256sum < "$repo/$workspace/Cargo.lock" | cut -c1-16; else echo nolock; fi
}

# Remove a tree in two steps, so no job ever clones a half-removed seed: the rename is atomic.
drop() {
  local tree="$1" gone
  [[ -d "$tree" && ! -L "$tree" ]] || return 0
  gone="$(dirname "$tree")/.gone.$$.$RANDOM"
  mv -- "$tree" "$gone" 2>/dev/null || return 0
  rm -rf -- "$gone" 2>/dev/null || true
}

evict() {
  local base="$1" tree seeds i
  # Leftovers of a removal that was cut.
  find "$root" -mindepth 3 -maxdepth 3 -name '.gone.*' -mmin +10 -exec rm -rf -- {} + 2>/dev/null || true
  for tree in "$base"/job-*; do
    [[ -d "$tree" && ! -L "$tree" ]] || continue
    if (($(age_min "$tree") > job_max_hours * 60)); then say "removing an abandoned job clone: $tree"; drop "$tree"; fi
  done
  for tree in "$root"/*/*/seed-*; do
    [[ -d "$tree" && ! -L "$tree" && -f "$tree/.used" ]] || continue
    if (($(age_min "$tree/.used") > seed_max_days * 1440)); then say "removing a seed unused for $seed_max_days days: $tree"; drop "$tree"; fi
  done
  mapfile -t seeds < <(ls -1dt "$base"/seed-*/.used 2>/dev/null || true)
  for ((i = seeds_kept; i < ${#seeds[@]}; i++)); do
    say "removing an older seed: $(dirname "${seeds[i]}")"; drop "$(dirname "${seeds[i]}")"
  done
  if (($(free_gib "$root") < min_free_gib)); then
    mapfile -t seeds < <(ls -1dtr "$root"/*/*/seed-*/.used 2>/dev/null || true)
    for tree in "${seeds[@]}"; do
      (($(free_gib "$root") < min_free_gib)) || break
      say "under $min_free_gib GiB free: removing the least recently used seed $(dirname "$tree")"; drop "$(dirname "$tree")"
    done
  fi
}

restore() {
  if ! owned_runner; then
    say "miss (${RUNNER_NAME:-no runner name} is not an owned Linux runner); cold build"
    return 0
  fi
  if [[ -n "${CARGO_TARGET_DIR:-}" ]]; then
    say "CARGO_TARGET_DIR is already $CARGO_TARGET_DIR; nothing linked"
    return 0
  fi
  if [[ ! -d "$root" ]]; then
    say "miss (no warm-target volume at $root on ${RUNNER_NAME})"
    in_place
    return 0
  fi
  local rc=0
  clones "$root" || rc=$?
  if ((rc != 0)); then
    echo "::warning title=warm target not cloned::$root on ${RUNNER_NAME} $( ((rc == 1)) && echo "does not clone files ($(findmnt -no FSTYPE --target "$root" 2>/dev/null || echo unknown filesystem))" || echo "is not writable by $(id -un)"); nothing was copied"
    in_place
    return 0
  fi
  local base seed job lock exact
  base="$root/$name/$(environment)"
  lock="$(lock_key)"
  job="$base/job-$RUNNER_NAME"
  mkdir -p "$base"
  drop "$job"
  evict "$base"
  if (($(free_gib "$root") < min_free_gib)); then
    say "miss ($(free_gib "$root") GiB free in $root, under $min_free_gib); cold build in $workspace/target"
    return 0
  fi
  exact="$base/seed-$lock"
  seed="$exact"
  [[ -f "$seed/.used" ]] || seed="$( { ls -1dt "$base"/seed-*/.used 2>/dev/null || true; } | head -n 1 | xargs -r dirname)"
  local outcome=miss started
  started="$(date +%s%N)"
  if [[ -n "$seed" && -d "$seed" ]]; then
    # A seed replaced while it is cloned leaves a partial clone: cp fails, and the job starts cold.
    if cp -a --reflink=always -- "$seed" "$job" 2>/dev/null; then
      touch -- "$seed/.used" 2>/dev/null || true
      [[ "$seed" == "$exact" ]] && outcome=hit || outcome=near
    else
      say "the seed changed while it was cloned; starting cold"
      drop "$job"
    fi
  fi
  mkdir -p "$job"
  touch -- "$job"
  rm -f -- "$job/.used"
  case "$outcome" in
    hit|near)
      say "$outcome: cloned $(du -sxh "$job" | cut -f1) in $(( ($(date +%s%N) - started) / 1000000 )) ms from $seed, built from $(head -c 40 "$job/.warm-source" 2>/dev/null | tr -cd '0-9a-f')$([[ $outcome == near ]] && echo " (another Cargo.lock: the crates it changed rebuild)")"
      replay "$job" || say "no source mtimes replayed; workspace crates rebuild" ;;
    miss) say "miss (no seed in $base); this job builds cold and its tree becomes the seed" ;;
  esac
  link_tree "$job" "$outcome" || drop "$job"
}

record() {
  if ! owned_runner || [[ ! -L "$link" ]]; then
    say "$workspace/target is not a linked warm tree; nothing to record"
    return 0
  fi
  local base job lock seed tree
  tree="$(in_place_base)/$(environment)/tree"
  if [[ "$(readlink -- "$link")" == "$tree" && -d "$tree" && ! -L "$tree" ]]; then
    python3 -I "$mtimes" record "$repo" "$tree/$manifest_name"
    git -C "$repo" rev-parse HEAD > "$tree/.warm-source" 2>/dev/null || true
    say "recorded $(du -sxh "$tree" | cut -f1) in place for the next job on $RUNNER_NAME"
    return 0
  fi
  base="$root/$name/$(environment)"
  job="$base/job-$RUNNER_NAME"
  if [[ "$(readlink -- "$link")" != "$job" || ! -d "$job" || -L "$job" ]]; then
    say "$workspace/target is not this job's clone; nothing to record"
    return 0
  fi
  lock="$(lock_key)"
  seed="$base/seed-$lock"
  local why=""
  if [[ "${HOST_WARM_SEED_BASE:-}" == true ]]; then why="a base branch run"
  elif [[ ! -f "$seed/.used" ]]; then why="no seed for this Cargo.lock yet"
  elif (($(age_min "$seed/.published") >= refresh_min)); then why="the seed is $(age_min "$seed/.published") min old"
  fi
  rm -f -- "$link"
  if [[ -z "$why" ]]; then
    say "the seed is $(age_min "$seed/.published") min old (refreshed after $refresh_min); this job's clone is removed"
    drop "$job"
    return 0
  fi
  # A tree with no finished build is not worth keeping over a seed that has one.
  if [[ -z "$(ls -A "$job" 2>/dev/null)" ]]; then drop "$job"; say "the tree is empty; nothing to record"; return 0; fi
  python3 -I "$mtimes" record "$repo" "$job/$manifest_name"
  git -C "$repo" rev-parse HEAD > "$job/.warm-source" 2>/dev/null || true
  touch -- "$job/.published" "$job/.used"
  local size; size="$(du -sxh "$job" | cut -f1)"
  drop "$seed"
  if mv -- "$job" "$seed" 2>/dev/null; then
    say "recorded $size as the seed of this Cargo.lock on $(hostname -s) ($why)"
  else
    say "another job recorded this seed first; this job's clone is removed"
    drop "$job"
  fi
}

"$command"
