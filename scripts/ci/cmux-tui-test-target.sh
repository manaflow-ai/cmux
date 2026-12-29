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
lock_wait_s="${CMUX_TUI_TEST_TARGET_LOCK_WAIT_S:-600}"  # a restore ends within 430 s
locked="" cut_mark="" own_tmp=""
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

# Two workflows save here, and their builds share nothing: cmux-tui-artifacts.yml's daemon job builds with the fast-test
# profile (target/fast-test), the base run's steps with the default one (target/debug). Under one key whoever came first
# in the hour kept the other's build out, and a restore took the newest of either: legs logged "hit" and still compiled
# about 775 crates (2026-12-24 to 12-26). So the daemon job has its own key; every other caller keeps the old one.
flavor=""
if [[ "${GITHUB_JOB:-}" == cmux-next-daemon-tests ]]; then flavor="fast-test-"; fi
environment="" prefix="" window="" key="" last_target_gib=""

# Compute the environment hash and R2 key lazily so `floor` and warm `restore` hits skip the
# toolchain/git/compiler probes altogether.
init_cache_key() {
  [[ -z "$key" ]] || return 0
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
  prefix="cmux-next-daemon-tests-cargo-${flavor}v1-$environment-"
  window="$(date -u +%Y%m%d)h$(date -u +%H)"
  key="$prefix$window"
}

# Only the daemon job builds with fast-test. The other callers' saves still held its folder from the time of the one key:
# 13 GB that each leg unpacked, never read and saved again, and that put the target over the save cap (2026-12-26, two
# legs on two hosts: 2,427 files, all written by the restore, none after it).
drop_other_profile() {
  [[ -z "$flavor" && -d "$target/fast-test" ]] || return 0
  say "removing target/fast-test ($(du -sxh "$target/fast-test" 2>/dev/null | cut -f1)): only the daemon job builds with that profile"
  rm -rf -- "$target/fast-test"
}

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

# The seconds until ci_steps.py kills this step (CI_STEP_DEADLINE), never under 0; empty outside such a step.
step_left_s() {
  [[ "${CI_STEP_DEADLINE:-}" =~ ^[0-9]+$ ]] || return 0
  local left=$((CI_STEP_DEADLINE - $(date +%s)))
  echo $((left > 0 ? left : 0))
}

workspace_build() { compgen -G "$target/debug/.fingerprint/acpmux-*" >/dev/null; }

# One restore at a time. Ten steps of ci/steps.d restore this target and a base linux leg runs several of them at once.
# Each downloaded and unpacked the same 27 GiB, and r2-cache.sh deletes older staging directories first, so they
# deleted each other's: "tar: Cannot open: No such file". Over 400 legs (2026-12-24 to 26) 27 lost an unpack that way,
# 31 cut one at 420 s, and 88 downloads bought nothing. A later step now waits and finds the build in place.
restore() {
  if ! command -v flock >/dev/null 2>&1; then  # a Mac runner: as before
    restore_target
    return 0
  fi
  local lock
  lock="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-tui-target-$(printf '%s' "$target" | cksum | cut -d ' ' -f 1).lock"
  exec 9>>"$lock"
  # Half of the step's time at most: the other half is for its own build, else a cold build becomes a killed step.
  local wait_s="$lock_wait_s" left
  left="$(step_left_s)"
  [[ -z "$left" ]] || ((wait_s <= left / 2)) || wait_s=$((left / 2))
  if ! flock -w "$wait_s" 9; then
    say "another step still restores after $wait_s s; nothing restored"
    exec 9>&-
    return 0
  fi
  locked=1 cut_mark="$lock.cut"
  restore_target
  exec 9>&-
}

restore_target() {
  # A target holding a workspace build (a reused self-hosted workspace) is kept. One holding third-party output only
  # is a Swatinem/rust-cache restore (pr-pipeline.yml's web-browser job, this job's push side): rust-cache drops the
  # workspace's crates before saving, so keeping it skipped the R2 target and rebuilt all 91 of them (5m19s, job
  # 140315082442, 2026-11-27). Set it aside, take the R2 target, and put it back only on a miss.
  local aside=""
  if [[ -d "$target/debug" ]]; then
    if workspace_build; then
      say "cmux-tui/target already holds a workspace build; kept, nothing restored"
      return 0
    fi
    aside="$target.third-party.$$"
    mv -- "$target" "$aside"
    say "cmux-tui/target holds third-party output only (a rust-cache restore); set aside, trying the full target"
  fi
  local outcome=miss
  restore_r2 && outcome=hit
  if [[ -n "$aside" ]]; then
    if [[ "$outcome" == hit ]]; then
      rm -rf -- "$aside"
    else
      rm -rf -- "$target"
      mv -- "$aside" "$target"
      say "kept the third-party output instead"
    fi
  fi
}

# The download, and what was unpacked beside the target. Only under the lock: without it that may be another step's.
drop_partial() {
  [[ -z "$own_tmp" ]] || rm -rf -- "$own_tmp"
  [[ -z "$locked" ]] || rm -rf -- "$target".r2-restoring.*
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
  # A restore this job already cut would be cut again: 7 more minutes for each later step.
  local job="${GITHUB_RUN_ID:-}.${GITHUB_RUN_ATTEMPT:-}.${GITHUB_JOB:-}"
  if [[ -n "$cut_mark" && "$(cat "$cut_mark" 2>/dev/null)" == "$job" ]]; then
    say "an earlier restore of this job was cut; cold build"
    return 1
  fi
  # ci_steps.py ends a step with SIGKILL, which no cleanup here survives. Steps of 180 to 300 s restore too, so the
  # restore ends 20 s before the step does.
  local started=$SECONDS status=0 bound_s=420 left
  left="$(step_left_s)"
  [[ -z "$left" ]] || ((bound_s <= left - 20)) || bound_s=$((left - 20))
  if ((bound_s < 30)); then
    say "the step ends in $left s; nothing restored"
    return 1
  fi
  init_cache_key
  # r2-cache.sh treats every error as a miss; the bound is ours. It downloads into a directory of its own and unpacks
  # beside the target; both go in every case. Until 2026-12-26 a cut one left them: a leg held two unpacked halves
  # (39 GiB) and two archives (13 GiB) to its end.
  own_tmp="$(mktemp -d "$tmp/cmux-tui-target.XXXXXX")"
  trap drop_partial EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  TMPDIR="$own_tmp" bash "$repo/scripts/ci/timeout.sh" "$bound_s" \
    bash "$repo/scripts/ci/r2-cache.sh" restore "$target" "$key" "$prefix" 9>&- || status=$?
  drop_partial
  trap - EXIT TERM INT
  if ((status != 0)); then
    say "restore ended with status $status after $((SECONDS - started)) s; removed what it unpacked, cold build"
    # Only a cut at the full bound says the next one is cut too; a short step's own end says nothing about a longer one.
    [[ -z "$cut_mark" ]] || ((bound_s < 420)) || printf '%s\n' "$job" >"$cut_mark"
    workspace_build || rm -rf -- "$target"
    return 1
  fi
  if [[ ! -d "$target/debug" ]]; then
    say "miss ($prefix*): cold build"
    return 1
  fi
  if [[ -f "$manifest" && ! -L "$manifest" ]]; then
    # Overlap removing any unused target/fast-test profile with restoring source mtimes under $repo.
    local drop_pid="" mtimes_rc=0
    drop_other_profile &
    drop_pid=$!
    python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" restore "$repo" "$manifest" || mtimes_rc=$?
    wait "$drop_pid" || true
    (( mtimes_rc == 0 )) || return "$mtimes_rc"
    say "hit in $((SECONDS - started)) s ($(du -sxh "$target" | cut -f1)); unchanged sources keep the build's mtimes"
  else
    drop_other_profile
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
  last_target_gib="$size_gib"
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
  if [[ ! -d "$target/debug" ]]; then
    say "no build in cmux-tui/target; nothing saved"
    return 0
  fi
  init_cache_key
  # The bucket keeps one save a window (r2-cache.sh skips a key it has): build nothing for a save that won't happen.
  local platform="${CI_CACHE_R2_NAMESPACE:-${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}}"
  if curl -sfI --max-time 20 "${CI_CACHE_R2_PUBLIC_URL%/}/v1/$platform/objects/$key.tar.zst" >/dev/null 2>&1; then
    say "the bucket already has $key; nothing saved"
    return 0
  fi
  drop_other_profile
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
  say "saving ${last_target_gib}G as $key"
  TMPDIR="$tmp" bash "$repo/scripts/ci/timeout.sh" 900 bash "$repo/scripts/ci/r2-cache.sh" save "$target" "$key" || say "save ended with status $?; nothing more to do"
}

"$command"
