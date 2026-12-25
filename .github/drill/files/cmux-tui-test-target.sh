#!/usr/bin/env bash
# The cmux_next_ daemon tests' cargo build, warm from the last feat-cmux-next push: restored from the CI cache bucket
# (R2, public reads) by a pull request, saved only by a feat-cmux-next push.
#
#   scripts/ci/cmux-tui-test-target.sh restore   before the cargo build (any run; never writes the bucket)
#   scripts/ci/cmux-tui-test-target.sh save      after it (a feat-cmux-next push with the write credentials only)
#   scripts/ci/cmux-tui-test-target.sh floor     before any cache restore: make room for the build, or fail fast
#
# Why: ci/steps.toml's `cmux-next-daemon-tests` step compiled 626 crates cold on every routed pull request (27 min of a
# 29 min step, and a slow one hit the step's 65-minute bound), and `agent-pane-real-acpmux` built acpmux cold (6.4 min).
# The push-only job they came from (cmux-tui-artifacts.yml's `cmux_next_ daemon tests`) restored a Swatinem/rust-cache
# entry, but the GitHub store is full and evicts it (no `cmux-tui-linux` entry existed on 2026-11-24), and rust-cache keeps
# third-party crates only: the cmux-tui and cmux-tui-core lib test builds were 18 of its 22 compile minutes.
#
# So the whole target is kept, the workspace's own crates too, with the source manifest of the checkout it was built
# from (scripts/blacksmith-testbox-source-mtimes.py, as scripts/ci/pool-warm-target.sh does on a pool runner). After a
# restore every source whose bytes equal the recorded ones gets its recorded mtime back; a changed, added or unrecorded
# file keeps its fresh mtime, so cargo rebuilds what it feeds and every crate that depends on it. Restore runs inside the
# step, after the ghostty-next submodule is checked out, so its sources match too.
#
# Trust: only a feat-cmux-next push writes (r2-cache.sh needs the next-cache-writer credentials, which a pull request
# never holds). A pull request restores into its own checkout's cmux-tui/target, which the runner wipes after the job, and
# nothing it builds is ever read by a later job.
#
# Key: cmux-next-daemon-tests-cargo-v1-<build environment>-<hour>. The environment is what cargo's fingerprints
# do not see (the pinned toolchain file, the host, its C compiler, the ghostty-next gitlink and the Zig pin) and the
# workspace path (fingerprints hold absolute paths). A save happens at most once an hour (r2-cache.sh skips a key the
# bucket has; a 4-hour window left pull requests 686-887 changed files behind, 28-40 min compiles, 2026-11-28), and a restore reads the newest save under the environment's prefix. r2_cache_prune.py keeps one day.
#
# Disk: a restore needs CMUX_TUI_TEST_TARGET_MIN_FREE_GIB (30) free, else it builds cold. A save drops incremental state
# first, and a target over CMUX_TUI_TEST_TARGET_MAX_GIB (28) saves nothing, so the last whole save stays the newest.
# A restore that fails or is cut removes the half-unpacked target. A target that already holds a workspace build is kept
# as is; one with third-party output only (a rust-cache restore) gives way to a hit and comes back on a miss.
#
# Floor: the build needs CMUX_TUI_TEST_TARGET_BUILD_FLOOR_GIB (25) free on the target's disk and in TMPDIR. Under it,
# `floor` drops the target's incremental state, then the whole leftover target (a reused self-hosted workspace keeps
# it), and fails the step when the disk is still under CMUX_TUI_TEST_TARGET_HARD_FLOOR_GIB (12): the build would die
# 15 minutes later on "No space left on device" or an ld Bus error (run 45737327859, 2026-11-26). The refusal names
# the runner and its free GiB, in the error and the step summary: on 2026-12-08 three daemon-test runs in a row died
# on runner disk (48060797137, 48070073390, 48079768384) and nothing on the run page said which runner. A failed push
# run is retried by main's cmux-tui-artifacts-retry.yml; a failed dispatch by the channel heal.
set -euo pipefail

command="${1:-}"
if [[ "$command" != restore && "$command" != save && "$command" != floor ]] || (($# != 1)); then
  echo "usage: $0 restore|save|floor" >&2
  exit 2
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
target="$repo/cmux-tui/target"
manifest="$target/.cmux-testbox-source-mtimes.tsv"
min_free_gib="${CMUX_TUI_TEST_TARGET_MIN_FREE_GIB:-30}"
# 28, not 14: the daemon tests' target is 21 GiB (runs 49007340549, 48995595726, 2026-12-12), so a 14 cap saved third-party
# output only (2.7 GB, no source manifest) and every restore rebuilt the workspace's crates: 27 of the job's 31 minutes
# (runs 49030791731, 49030682258). A kept workspace build restores in seconds with unchanged sources at their mtimes.
max_gib="${CMUX_TUI_TEST_TARGET_MAX_GIB:-28}"
build_floor_gib="${CMUX_TUI_TEST_TARGET_BUILD_FLOOR_GIB:-25}"
hard_floor_gib="${CMUX_TUI_TEST_TARGET_HARD_FLOOR_GIB:-12}"
export CI_CACHE_R2_PUBLIC_URL="${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache-next.cmux.com}"
say() { echo "cmux-tui test target: $*"; }
# A counted, greppable line (`cmux-gh log search OWNER/REPO 'cmux-tui-test-target-metric'`), also in the job summary, so a
# partial save or a restore without the source manifest shows as a count instead of passing as a hit. kind: warn|info.
metric() {
  local kind="$1" name="$2" detail="$3"
  echo "cmux-tui-test-target-metric: $name=1 $detail"
  if [[ "$kind" == warn ]]; then
    echo "::warning title=cmux-tui test target $name::$detail"
  fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "- cmux-tui test target \`$name\`: $detail" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
}
# realpath -m is GNU-only: macOS's realpath takes only -q, so a Mac fleet step died at its first path flag
# (2026-11-30, step 5ca89cc230ba3684342d935c: "realpath: illegal option -- m"). Python's realpath resolves a
# path that need not exist, as -m does, on both.
# shellcheck source=scripts/ci/lib/cmux-next-gate-cargo.sh
source "$repo/scripts/ci/lib/cmux-next-gate-cargo.sh"
# A cargo build is under the gate's profile folder, under debug (acpmux's own build, below), or both. Only debug was
# looked for, so a gate build that started without a cache counted as no build and was never saved.
has_build() { [[ -d "$target/$cmux_next_gate_profile" || -d "$target/debug" ]]; }
has_workspace_build() {
  compgen -G "$target/$cmux_next_gate_profile/.fingerprint/acpmux-*" >/dev/null || compgen -G "$target/debug/.fingerprint/acpmux-*" >/dev/null
}
realpath_m() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }

# Only in GitHub Actions on this repository: a laptop or a lane keeps its own target.
if [[ "${GITHUB_ACTIONS:-}" != true || "${GITHUB_REPOSITORY:-}" != manaflow-ai/cmux ]]; then
  say "not a manaflow-ai/cmux Actions run; nothing to $command"
  exit 0
fi
# A runner that moves cargo's target elsewhere keeps its own (a fleet runner's shared target): never replace it.
if [[ -n "${CARGO_TARGET_DIR:-}" && "$(realpath_m "$CARGO_TARGET_DIR")" != "$target" ]]; then
  say "CARGO_TARGET_DIR is $CARGO_TARGET_DIR, not cmux-tui/target; nothing to $command"
  exit 0
fi

# Cargo can independently locate intermediate artifacts and also accepts a target-dir config env alias.
# Only accept explicit overrides that name our exact private directory. Relative/template paths may resolve
# differently in Cargo's workspace; do not prune, restore or publish a target we cannot account for.
if [[ "${CARGO_BUILD_TARGET_DIR+x}" == x && "${CARGO_BUILD_TARGET_DIR-}" != "$target" ]]; then
  say "CARGO_BUILD_TARGET_DIR does not name cmux-tui/target; nothing to $command"
  exit 0
fi
if [[ "${CARGO_BUILD_BUILD_DIR+x}" == x && "${CARGO_BUILD_BUILD_DIR-}" != "$target" ]]; then
  say "CARGO_BUILD_BUILD_DIR does not name cmux-tui/target; nothing to $command"
  exit 0
fi

environment="$( {
  cat "$repo/cmux-tui/rust-toolchain.toml"
  uname -m
  grep -E '^(ID|VERSION_ID)=' /etc/os-release 2>/dev/null || true
  cc --version 2>/dev/null | head -n 1 || true
  clang --version 2>/dev/null | head -n 1 || true
  git -C "$repo" rev-parse HEAD:ghostty-next 2>/dev/null || echo no-ghostty-next
  sha256sum < "$repo/scripts/ci/zig-tarballs.sha256" 2>/dev/null || true
  echo "$repo"
} | sha256sum | cut -c1-16)"
prefix="cmux-next-daemon-tests-cargo-v1-$environment-"
window="$(date -u +%Y%m%d)h$(date -u +%H)"
key="$prefix$window"

free_gib() { df -Pk "$1" | awk 'NR == 2 { printf "%d", $4 / 1048576 }'; }

# Pick the temp directory for r2-cache.sh downloads/staging. Elastic Linux runners often mount /tmp as a
# 20 GiB tmpfs while RUNNER_TEMP sits on the workspace disk with hundreds of GiB free; preferring RUNNER_TEMP
# when TMPDIR is unset avoids false <30 GiB restore misses and keeps r2-cache.sh off the small tmpfs.
pick_r2_tmp() {
  if [[ -n "${TMPDIR:-}" ]]; then
    printf '%s\n' "$TMPDIR"
    return 0
  fi
  local def="/tmp"
  if [[ -n "${RUNNER_TEMP:-}" && -d "$RUNNER_TEMP" && -w "$RUNNER_TEMP" ]]; then
    if [[ ! -d "$def" ]]; then
      printf '%s\n' "$RUNNER_TEMP"
      return 0
    fi
    local def_free rt_free
    def_free="$(free_gib "$def" 2>/dev/null || true)"
    rt_free="$(free_gib "$RUNNER_TEMP" 2>/dev/null || true)"
    if [[ -n "$rt_free" && "$rt_free" =~ ^-?[0-9]+$ ]] && { [[ ! "$def_free" =~ ^-?[0-9]+$ ]] || ((rt_free > def_free)); }; then
      printf '%s\n' "$RUNNER_TEMP"
      return 0
    fi
  fi
  printf '%s\n' "$def"
}

floor() {
  local here="$repo/cmux-tui" tmp="${TMPDIR:-/tmp}" free tmp_free
  free="$(free_gib "$here")"
  tmp_free="$(free_gib "$tmp")"
  if ((free >= build_floor_gib && tmp_free >= build_floor_gib)); then
    say "floor ok: ${free} GiB free here, ${tmp_free} GiB in $tmp (floor $build_floor_gib)"
    return 0
  fi
  say "under the $build_floor_gib GiB build floor: ${free} GiB free here, ${tmp_free} GiB in $tmp"
  if [[ -d "$target" ]]; then
    say "the leftover target is $(du -sxh "$target" 2>/dev/null | cut -f1); dropping its incremental state"
    find "$target" -mindepth 1 -maxdepth 3 -type d -name incremental -prune -exec rm -rf -- {} +
    free="$(free_gib "$here")"
    if ((free < build_floor_gib)); then
      say "still ${free} GiB free; removing the leftover target (cold build)"
      rm -rf -- "$target"
    fi
  fi
  free="$(free_gib "$here")"
  tmp_free="$(free_gib "$tmp")"
  df -Ph "$here" "$tmp" || true
  if ((free < hard_floor_gib || tmp_free < hard_floor_gib)); then
    local runner="${RUNNER_NAME:-an unnamed runner}"
    local refused="runner $runner refused: ${free} GiB free here, ${tmp_free} GiB in $tmp, under the $hard_floor_gib GiB floor after removing this workspace's cargo target; the build would die on No space left on device (a failed push run is retried by cmux-tui-artifacts-retry.yml, a failed dispatch by the channel heal)"
    echo "::error title=runner disk under the floor on $runner::$refused" >&2
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then echo "**Runner disk under the floor:** $refused" >>"$GITHUB_STEP_SUMMARY" || true; fi
    return 1
  fi
  say "now ${free} GiB free here, ${tmp_free} GiB in $tmp"
}

# A profile folder (target/debug, target/fast-test) that holds this workspace's own crates, not third-party output only.
workspace_build() { compgen -G "$1/.fingerprint/acpmux-*" >/dev/null; }

restore() {
  if [[ "${DRILL_VARIANT:-}" == cold ]]; then say "drill: cold, not asked"; return 0; fi
  # Kept only when the folder the daemon tests build in (cmux-next-daemon-tests.sh's profile) is already built here: by
  # an earlier restore, or by this leg. A build in another folder says nothing about it. Until 2026-12-25 any acpmux
  # build under target/debug counted, so a leg whose earlier step built there (session-move-tests,
  # wire-manifest-current, wire-lockstep-peers) never asked for the saved build: 206 of 300 `base linux` legs.
  local gate_profile=$cmux_next_gate_profile aside="" outcome=miss dir name kept=()
  if workspace_build "$target/$gate_profile"; then
    say "cmux-tui/target already holds a $gate_profile workspace build; kept, nothing restored"
    return 0
  fi
  # The saved build always unpacks into an empty target. What the leg built is set aside meanwhile.
  if [[ -d "$target" && -n "$(ls -A "$target")" ]]; then
    aside="$target.own.$$"
    mv -- "$target" "$aside"
    say "cmux-tui/target holds no $gate_profile workspace build; its content is set aside, trying the saved target"
  fi
  restore_r2 && outcome=hit
  [[ -n "$aside" ]] || return 0
  if [[ "$outcome" != hit ]]; then
    rm -rf -- "$target"
    mv -- "$aside" "$target"
    say "kept what was built here instead"
    return 0
  fi
  # Each folder comes whole from one side, so no folder mixes two builds: this leg's own where it holds a workspace build
  # or the saved target has none, the saved one otherwise. Third-party output only (a Swatinem/rust-cache restore, which
  # drops the workspace's crates) gives way: keeping it rebuilt all 91 of them (5m19s, job 140315082442, 2026-11-27).
  for dir in "$aside"/*/; do
    [[ -d "$dir" ]] || continue
    dir="${dir%/}"; name="${dir##*/}"
    if workspace_build "$dir" || [[ ! -e "$target/$name" ]]; then
      rm -rf -- "${target:?}/$name"
      mv -- "$dir" "$target/$name"
      kept+=("$name")
    fi
  done
  rm -rf -- "$aside"
  say "this leg's own folders put back: ${kept[*]:-none}"
}

# Returns 0 when the bucket's target landed in cmux-tui/target, 1 otherwise (cmux-tui/target then holds nothing).
restore_r2() {
  mkdir -p "$target"
  local tmp free tmp_free
  tmp="$(pick_r2_tmp)"
  free="$(free_gib "$target")"
  tmp_free="$(free_gib "$tmp")"
  if ((free < min_free_gib || tmp_free < min_free_gib)); then
    say "miss (${free} GiB free here, ${tmp_free} GiB in $tmp; under $min_free_gib); cold build"
    return 1
  fi
  local started=$SECONDS status=0
  # r2-cache.sh treats every error as a miss; the bound is ours, and a cut unpack leaves nothing behind.
  TMPDIR="$tmp" bash "$repo/scripts/ci/timeout.sh" 420 bash "$repo/scripts/ci/r2-cache.sh" restore "$target" "$key" "$prefix" || status=$?
  if ((status != 0)); then
    say "restore ended with status $status after $((SECONDS - started)) s; removing what it unpacked, cold build"
    rm -rf -- "$target"
    return 1
  fi
  if ! has_build; then
    say "miss ($prefix*): cold build"
    return 1
  fi
  if [[ -f "$manifest" && ! -L "$manifest" ]]; then
    python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" restore "$repo" "$manifest"
    say "hit in $((SECONDS - started)) s ($(du -sxh "$target" | cut -f1)); unchanged sources keep the build's mtimes"
  else
    say "hit in $((SECONDS - started)) s, third-party crates only (no source manifest); workspace crates rebuild"
    metric warn restore_no_source_manifest "restore hit without the source manifest: the saved target was partial, so the workspace crates rebuild cold (a save over the size cap, scripts/ci/cmux-tui-test-target.sh)"
  fi
  rm -f -- "$manifest"
  return 0
}

pruned_target_fits() {
  # Called in a conditional: explicitly propagate failures instead of relying on errexit.
  find "$target" -mindepth 1 -maxdepth 3 -type d -name incremental -prune -exec rm -rf -- {} + || return 2
  rm -f -- "$manifest" || return 2
  local size_kib size_gib
  size_kib="$(du -sxk "$target" | awk 'NR == 1 { print $1 }')" || return 2
  [[ "$size_kib" =~ ^(0|[1-9][0-9]*)$ ]] || return 2
  size_gib="$((size_kib / 1048576))"
  # Over the cap, save nothing. A third-party-only save took the hour's key and every restore that hour unpacked
  # it and rebuilt the workspace cold: base linux (2/4) job 151076962237 held 36 GiB (the restored 22 GiB plus
  # its own builds) and saved 2.7 GB as ...h14 at 14:08Z on 2026-12-13; the daemon job's whole 22 GiB save at
  # 14:12Z then read "already exists", and the next restores (jobs 151099015230, 151104840387) rebuilt for 35 min.
  # Saving nothing keeps the last whole save newest, so a restore takes it and rebuilds only the changed crates.
  if ((size_kib > max_gib * 1048576)); then
    say "the target is $size_gib GiB ($size_kib KiB), over $max_gib: nothing saved (the last whole save stays the newest)"
    metric warn save_refused_over_cap "the target is $size_gib GiB ($size_kib KiB), over the $max_gib GiB cap: nothing saved, so restores keep the last whole save (shrink this job's target or raise CMUX_TUI_TEST_TARGET_MAX_GIB)"
    return 1
  fi
  return 0
}

save() {
  if [[ "${GITHUB_EVENT_NAME:-}" != push || "${GITHUB_REF:-}" != refs/heads/feat-cmux-next ]]; then
    say "only a feat-cmux-next push saves; nothing saved"
    return 0
  fi
  if ! has_build; then
    say "no build in cmux-tui/target; nothing saved"
    return 0
  fi
  # The bucket keeps one save a window (r2-cache.sh skips a key it has): build nothing for a save that won't happen.
  local platform="${CI_CACHE_R2_NAMESPACE:-${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}}"
  if curl -sfI --max-time 20 "${CI_CACHE_R2_PUBLIC_URL%/}/v1/$platform/objects/$key.tar.zst" >/dev/null 2>&1; then
    say "the bucket already has $key; nothing saved"
    return 0
  fi
  # An already oversized build cannot be saved. Do not spend the nine-minute prewarm
  # budget before discovering that; recheck after prewarming because it can grow the target.
  pruned_target_fits || { local cap_status=$?; if ((cap_status == 1)); then return 0; fi; return "$cap_status"; }
  # ci/steps.toml's agent-pane-real-acpmux restores this target and builds `-p acpmux --bin acpmux` alone. Cargo
  # resolves features over the packages one command names (dev-dependencies too, for `cargo test`), so the daemon
  # tests' build gives 159 third-party crates other features than acpmux's own build, other hashes, and every
  # agent-pane run rebuilt about 200 crates after a "hit" (5.8 to 9.1 min, no faster than a miss: 16 jobs,
  # 2026-11-26). Building acpmux here too puts its own feature set in the saved target.
  # Leave the 15-minute upload budget inside the workflow's 26-minute step, even on a cold prewarm.
  (cd "$repo/cmux-tui" && CARGO_INCREMENTAL=0 bash "$repo/scripts/ci/timeout.sh" --kill-after=10 540 \
    cargo build --locked -p acpmux --bin acpmux) \
    || say "cargo build -p acpmux ended with status $?; saving the test build as it is"
  pruned_target_fits || { local cap_status=$?; if ((cap_status == 1)); then return 0; fi; return "$cap_status"; }
  python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" record "$repo" "$manifest"
  local tmp
  tmp="$(pick_r2_tmp)"
  say "saving $(du -sxh "$target" | cut -f1) as $key"
  TMPDIR="$tmp" bash "$repo/scripts/ci/timeout.sh" 900 bash "$repo/scripts/ci/r2-cache.sh" save "$target" "$key" || say "save ended with status $?; nothing more to do"
}

"$command"
