#!/usr/bin/env bash
# Warm cargo target for the cmux-tui legs of .github/workflows/cmux-tui-build-package.yml,
# kept on a Blacksmith sticky disk: the Cloud machine channel's Linux musl legs (lto=thin)
# and the shipped fat-LTO legs (both musl targets and aarch64-apple-darwin built on Linux),
# each on its own disk, so thin and fat objects never mix.
#
# usage: scripts/ci/machine-channel-warm-target.sh restore|record|probe|release DISK TRIPLE
#        scripts/ci/machine-channel-warm-target.sh pool-dir TRIPLE
#
# Why: the legs restored a Swatinem/rust-cache entry, which holds dependency
# builds only. Every leg compiled all 138 workspace crates (ghostty-vt-sys's zig
# build, cmux-tui-core, acpmux, cmux-tui), and the entry itself was useless or
# gone on 12 of 16 legs: an exact-key hit built with an older release profile
# (the key leaves the profile out, and an exact hit is never saved again), or
# no entry at all a few minutes after it was saved (evicted). The build step
# ranged 4.28 to 7.57 min over 8 builds (2026-11-13). A sticky disk is the
# previous build's whole target dir, mounted in seconds and never evicted.
#
# restore (before the build): when DISK is mounted, link cmux-tui/target and
# the cargo registry to it (on a pool runner only the target: HOME keeps the
# registry, and a link there outlived the job), then give every source file whose content equals
# the one the snapshot was built from its recorded mtime back
# (scripts/blacksmith-testbox-source-mtimes.py), so Cargo rebuilds only what
# changed. A changed file keeps its fresh mtime: correctness never depends on
# the snapshot. Without a mounted disk it does nothing (cold build).
#
# record (after "Stage binary", in its own step, before the sticky disk's post
# step commits it; never in the build step, whose output the prune may remove):
# bound the disk (scripts/blacksmith-testbox-target-prune.sh), then record the
# source mtimes and the commit next to the artifacts. The prune removes
# target/TRIPLE (often the disk's least recently modified entry) only when it
# alone is over the bound, and only here, after staging read its binaries
# (#45963 kept it in record and pruned in restore; restore no longer prunes).
#
# MACHINE_CHANNEL_WARM_TOOLCHAIN (optional): what built the disk that Cargo does not
# track, such as the macOS cross toolchain (clang, lld, zig, the SDK version label)
# and the framework stubs it links against. record stores it; restore empties a
# disk whose stored value differs, or that has none, before linking it, so a new
# toolchain starts cold instead of linking objects the old one made. Unset, the
# disk is used as recorded (the thin legs).
#
# Pool runners (RUNNER_NAME cmux-runner-pool-*) mount no sticky disk, but keep HOME across
# jobs. There DISK may be the runner slot's own directory, `pool-dir TRIPLE` prints it
# ($HOME/.cache/cmux-next-ci/cmux-tui-fat-warm/RUNNER/TRIPLE), and it counts as mounted.
# When MACHINE_CHANNEL_WARM_POOL_JOB is set, pool-dir adds a private jobs/<job> folder. The
# previous job's target is kept as a seed at the slot/triple root, cloned into the private folder
# with reflinks, and atomically promoted after record. This prevents concurrent Cargo processes
# from sharing locks while retaining incremental objects for the next job.
# Why: the aarch64-apple-darwin cross leg runs on pool hosts and built cold every push,
# 1475 s for the build step (job 139565194555, 2026-11-25: 270 workspace and 102 dependency
# crates recompiled after an exact R2 hit). Pool hosts are shared and have run out of disk
# (jobs 139596782005, 45713322066), so a pool tree is bounded tighter: record prunes it to
# MACHINE_CHANNEL_WARM_POOL_MAX_BYTES (48 GiB), and restore and release remove it outright when
# the filesystem has less than MACHINE_CHANNEL_WARM_POOL_MIN_FREE_BYTES (20 GiB) free: a cold
# build, never a full disk. The floor was 40 GiB, sized for a 39 GB tree; the darwin tree
# records 7.7 GB, and a pool host held 38.6 GB free after recording it, so 40 GiB removed
# every tree it had just recorded and the leg never ran warm (job 140059291498, 2026-11-26).
# 20 GiB still leaves room for a whole darwin build (7.7 GB of output) beside the tree.
# release runs last in the job ("Release the pool warm target"), never in record: the steps
# after record read cmux-tui/target through the link (the workspace delta's pack, the R2
# dependency save), and record's removal left them a dangling link, so the darwin leg saved
# neither (job 140189679068, 2026-11-26: "pool tree removed after record", then "cargo delta:
# no cmux-tui/target ...; nothing packed" and "r2-cache: cmux-tui/target does not exist").
# After a pool probe misses, the workflow's R2 restore may fill cmux-tui/target; restore
# replaces the missed tree with that checkout instead of refusing, so later jobs warm up (kept only
# when MACHINE_CHANNEL_WARM_SEED_EXACT=true says the restore was an exact, same-stamp hit).
# `probe` prints hit when DISK holds a recorded, nonempty cross-target directory built with the current
# toolchain stamp (the workflow skips the R2 restore then), else miss.
#
# Build output here is for an explicit zig -Dtarget (the musl triple, never the
# host), so ghostty-vt-sys's library does not depend on the build host's CPU.
# The mtimes helper drops output built on another CPU model; its CPU
# fingerprint is pinned to the triple, so it keeps this output on every host.
set -euo pipefail

# A persistent runner is a pool-startup.sh slot (cmuxterm-hq build-fleet/swift-linux-builder/gha-runners): it
# keeps HOME across jobs. GCP pool VMs name theirs cmux-runner-pool-*; owned dedicated servers run the same
# script under their host's own name and every slot's .env sets the job-done
# hook below. Keyed on the name alone, the aarch64-apple-darwin leg of Chip run 46640264235 (2026-12-01, on an
# owned server) found no warm target and rebuilt every workspace crate: 65 min.
# An owned elastic runner (cmux-ci tools/owned-runners/tools/owned_elastic_runners.py) is one systemd unit per job,
# cmux-el-<host>-el-<hex> (or a persistent cmux-elp-<host>-el-pN), and every unit on a host shares HOME
# (CMUX_RUNNER_HOME), which outlives them. Its job-done hook is /opt/cmux-elastic/job-completed.sh, so the check
# above said no, and its name is new each job, so a tree keyed by it would never be found again: the owned
# aarch64-apple-darwin leg built cold, 40+ min for the build step (run 48157395094, 2026-12-08, a hosted runner),
# where Blacksmith's sticky disk hit and built in about 7. claim_tree below hands it the tree a finished unit left.
elastic_runner() { [[ "$RUNNER_NAME" == *-el-* && -n "${CMUX_RUNNER_HOME:-}" && "$CMUX_RUNNER_HOME" == "$HOME" ]]; }
pool_runner() {
  [[ "${RUNNER_NAME:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && "${HOME:-}" == /* ]] || return 1
  [[ "$RUNNER_NAME" == cmux-runner-pool-* || "${ACTIONS_RUNNER_HOOK_JOB_COMPLETED:-}" == /usr/local/sbin/cmux-runner-job-done.sh ]] \
    || elastic_runner
}
pool_namespace="${MACHINE_CHANNEL_WARM_POOL_NAMESPACE:-fat}"
[[ "$pool_namespace" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid pool namespace: $pool_namespace" >&2; exit 2; }
pool_job="${MACHINE_CHANNEL_WARM_POOL_JOB:-}"
[[ -z "$pool_job" || "$pool_job" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { echo "invalid pool job: $pool_job" >&2; exit 2; }
pool_root() {
  local base="$HOME/.cache/cmux-next-ci/cmux-tui-fat-warm"
  # Keep the historical fat path stable; new namespaces (thin) get an isolated tree.
  if [[ "$pool_namespace" == fat ]]; then printf '%s' "$base"; else printf '%s/%s' "$base" "$pool_namespace"; fi
}

# A unit is gone only when systemd says so for both names it can have ("inactive" or "failed"); no systemctl, or
# an answer it cannot give, keeps the tree where it is: a cold build, never a tree pulled from under a live job.
unit_gone() {
  local u state
  for u in "cmux-el-$1.service" "cmux-elp-$1.service"; do
    state="$(systemctl show -p ActiveState --value "$u" 2>/dev/null)" || return 1
    [[ "$state" == inactive || "$state" == failed ]] || return 1
  done
}
# Prefer a compatible cross-target payload before taking the newest abandoned tree.
# A recorded tree may have been pruned, or built with another toolchain. The
# fallback still permits recovering partial/unrecorded state as before.
claim_candidate_ready() {
  local target="$1/target" triple="$2" recorded=""
  [[ -f "$target/.machine-channel-warm-source" && ! -L "$target/.machine-channel-warm-source" \
     && -d "$target/$triple" && ! -L "$target/$triple" \
     && -n "$(ls -A "$target/$triple" 2>/dev/null)" ]] || return 1
  if [[ -f "$target/.machine-channel-warm-toolchain" && ! -L "$target/.machine-channel-warm-toolchain" ]]; then
    recorded="$(head -c 4096 "$target/.machine-channel-warm-toolchain" 2>/dev/null)" || return 1
  fi
  [[ "$recorded" == "${MACHINE_CHANNEL_WARM_TOOLCHAIN:-}" ]]
}

# One rename, so two jobs never claim the same tree. Within each tier, newest
# comes first. Never move a live unit's tree, even when its cache is compatible.
claim_tree() {
  local mine cand owner tier
  mine="$(pool_root)/$RUNNER_NAME/$1"
  [[ ! -e "$mine" ]] && elastic_runner && command -v systemctl >/dev/null 2>&1 || return 0
  for tier in ready fallback; do
    while IFS= read -r cand; do
      if [[ "$tier" == ready ]]; then
        claim_candidate_ready "$cand" "$1" || continue
      fi
      owner="$(basename "$(dirname "$cand")")"
      [[ "$owner" != "$RUNNER_NAME" && "$owner" == *-el-* ]] && unit_gone "$owner" || continue
      mkdir -p "$(dirname "$mine")"
      if mv -T "$cand" "$mine" 2>/dev/null; then
        rmdir "$(dirname "$cand")" 2>/dev/null || true
        echo "pool warm target: claimed the tree $owner left" >&2
        return 0
      fi
    done < <(ls -1dt "$(pool_root)"/*/"$1" 2>/dev/null)
  done
}

# Trees gone units left past the newest SPARE for TRIPLE go. A tree is claimed only when a unit starts with none of
# its own, so every leg that ran beside another left one more, and nothing took them (2026-12-13: one runner host
# held five 20 GiB thin trees from finished units within four hours, and nothing else could reclaim them). Each victim is first renamed (one rename, as claim_tree's), so a unit claiming it at the same
# moment either gets it whole or never sees it. A live unit's tree, or one systemd cannot place, is never touched.
pool_spare="${MACHINE_CHANNEL_WARM_POOL_SPARE:-1}"
[[ "$pool_spare" =~ ^[0-9]+$ ]] || { echo "invalid pool spare: $pool_spare" >&2; exit 2; }
trim_gone_trees() {
  local cand owner kept=0 victim
  elastic_runner && command -v systemctl >/dev/null 2>&1 || return 0
  while IFS= read -r cand; do
    owner="$(basename "$(dirname "$cand")")"
    [[ "$owner" != "$RUNNER_NAME" && "$owner" == *-el-* ]] && unit_gone "$owner" || continue
    if ((kept < pool_spare)); then kept=$((kept + 1)); continue; fi
    victim="$(pool_root)/.trim.$RUNNER_NAME.$owner.$1"
    if mv -T "$cand" "$victim" 2>/dev/null; then
      rmdir "$(dirname "$cand")" 2>/dev/null || true
      rm -rf --one-file-system "$victim"
      echo "pool warm target: removed the tree $owner left (past $pool_spare spare)" >&2
    fi
  done < <(ls -1dt "$(pool_root)"/*/"$1" 2>/dev/null)
}

if [[ "${1:-}" == pool-dir ]] && (($# == 2)); then
  [[ "$2" =~ ^[a-z0-9_]+-[a-z0-9_-]+$ ]] || { echo "invalid triple: $2" >&2; exit 2; }
  pool_runner || exit 0
  # Claim before either layout: a private job (MACHINE_CHANNEL_WARM_POOL_JOB) clones its seed from
  # $(pool_root)/$RUNNER_NAME/TRIPLE/target, and an elastic runner's name is new every job, so without
  # the claim that seed never exists. Every thin machine-channel leg then re-seeded 19G from the R2
  # restore and rebuilt acpmux from scratch (run 49359180748, 2026-12-14: 305 s seed, 587 s acpmux,
  # 28 min for the x86_64 job; goal cloud-fix-to-machine).
  # Detector: scripts/ci/tests/machine-channel-warm-target-claim.test.sh.
  claim_tree "$2"
  trim_gone_trees "$2"
  if [[ -z "$pool_job" ]]; then
    printf '%s/%s/%s\n' "$(pool_root)" "$RUNNER_NAME" "$2"
  else
    printf '%s/%s/%s/jobs/%s\n' "$(pool_root)" "$RUNNER_NAME" "$2" "$pool_job"
  fi
  exit 0
fi
if (($# != 3)) || [[ "$1" != restore && "$1" != record && "$1" != probe && "$1" != release ]]; then
  echo "usage: $0 restore|record|probe|release DISK TRIPLE | pool-dir TRIPLE" >&2
  exit 2
fi
command=$1 disk=$2 triple=$3
[[ "$triple" =~ ^[a-z0-9_]+-[a-z0-9_-]+$ ]] || { echo "invalid triple: $triple" >&2; exit 2; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
target="$disk/target"
pool_base="$(pool_root)/$RUNNER_NAME/$triple"
pool_seed="$pool_base/target"
link="$repo/cmux-tui/target"
manifest="$target/.cmux-testbox-source-mtimes.tsv"
source_record="$target/.machine-channel-warm-source"
toolchain_record="$target/.machine-channel-warm-toolchain"
toolchain="${MACHINE_CHANNEL_WARM_TOOLCHAIN:-}"
registry="${CARGO_HOME:-$HOME/.cargo}/registry"
seed_lock_fd=""

# A private job clones and promotes the shared seed while other jobs on the same runner host may
# do the same. Keep the whole clone/promotion and stale-seed cleanup under one lock. The fd loop
# preserves the jobserver descriptors cargo may have handed this shell and parses on macOS bash 3.2.
seed_lock_acquire() {
  [[ -n "$pool_job" ]] || return 0
  command -v flock >/dev/null 2>&1 || return 1
  mkdir -p "$pool_base"
  local fd=10
  while { true >&"$fd"; } 2>/dev/null || { true <&"$fd"; } 2>/dev/null; do fd=$((fd + 1)); done
  eval "exec $fd>>\"$pool_base/.target-seed.lock\""
  if ! flock "$fd"; then
    eval "exec $fd>&-"
    return 1
  fi
  seed_lock_fd="$fd"
}
seed_lock_release() {
  [[ -n "$seed_lock_fd" ]] || return 0
  eval "exec $seed_lock_fd>&-"
  seed_lock_fd=""
}
# 100 GiB, from measured use: after a build a leg's disk held 33.6-44.5 GB (run 44240874997,
# 2026-11-18: thin x86_64 33.6 GB, thin aarch64 44.5 GB, fat x86_64 41.0 GB, fat aarch64
# 38.8 GB; the same within 0.01 GB over 4 runs each). The old 40 GiB bound ("about 10 GB" per
# leg) was below that, so the prune removed whole top-level entries once a disk passed it: the
# leg's own target/<triple> (then "Stage binary" failed) or groups/ (groups 2-6 built cold).
# 100 GiB is 2.2x the largest leg and the bound the Testbox prune settled on
# (scripts/blacksmith-testbox-target-prune.sh). record caps it at 80% of the disk's real
# size (df), so it never exceeds the sticky disk, and prints that size and the largest entries.
# tests/test_ci_cmux_tui_fat_warm_target.py keeps it above measured use.
max_bytes="${MACHINE_CHANNEL_WARM_MAX_BYTES:-$((100 * 1024 * 1024 * 1024))}"
pool_max_bytes="${MACHINE_CHANNEL_WARM_POOL_MAX_BYTES:-$((48 * 1024 * 1024 * 1024))}"
pool_min_free="${MACHINE_CHANNEL_WARM_POOL_MIN_FREE_BYTES:-$((20 * 1024 * 1024 * 1024))}"

# DISK is this pool runner slot's own tree (never a path outside it).
pool_disk() {
  pool_runner || return 1
  [[ "$disk" == "$pool_base" || ( -n "$pool_job" && "$disk" == "$pool_base/jobs/$pool_job" ) ]]
}
usable_disk() { mountpoint -q "$disk" 2>/dev/null || pool_disk; }
df_bytes() {
  local field="$1" path="$2" value column
  value="$(df -B1 --output="$field" "$path" 2>/dev/null | tail -n 1 | tr -cd '0-9')"
  if [[ -n "$value" ]]; then
    printf '%s\n' "$value"
    return 0
  fi
  case "$field" in
    size) column=2 ;;
    used) column=3 ;;
    avail) column=4 ;;
    *) return 1 ;;
  esac
  df -k "$path" 2>/dev/null | tail -n 1 | awk -v column="$column" '{print $column * 1024}'
}
free_bytes() { df_bytes avail "$1"; }
du_bytes() {
  if du --version >/dev/null 2>&1; then
    du -sxB1 "$1" | cut -f1
  else
    du -sk "$1" | awk '{print $1 * 1024}'
  fi
}
copy_without_overwriting() {
  local source="$1" destination="$2"
  if cp -a --update=none "$source" "$destination" 2>/dev/null; then
    return 0
  fi
  cp -R -n "$source" "$destination"
}
# A pool tree below the free-space floor goes: the host's other jobs need the room more.
pool_room() {
  pool_disk || return 0
  mkdir -p "$disk"
  local avail
  avail="$(free_bytes "$disk")"
  [[ -n "$avail" ]] || return 0
  if ((avail < pool_min_free)); then
    echo "warm target: miss (pool host has $avail bytes free, under $pool_min_free); removing $target"
    rm -rf "$target"
    return 1
  fi
}

cpuinfo="${RUNNER_TEMP:-/tmp}/machine-channel-warm-cpu-$triple"
printf 'model name\t: zig -Dtarget=%s\nflags\t: %s\n' "$triple" "$triple" > "$cpuinfo"
export CMUX_TESTBOX_CPUINFO="$cpuinfo"

probe() {
  usable_disk || { echo miss; return 0; }
  local recorded="" probe_source="$source_record" probe_toolchain="$toolchain_record" probe_target="$target"
  if [[ -n "$pool_job" ]]; then
    probe_source="$pool_seed/.machine-channel-warm-source"
    probe_toolchain="$pool_seed/.machine-channel-warm-toolchain"
    probe_target="$pool_seed"
  fi
  [[ -f "$probe_toolchain" && ! -L "$probe_toolchain" ]] && recorded="$(head -c 4096 "$probe_toolchain")"
  if [[ -f "$probe_source" && ! -L "$probe_source" && "$recorded" == "$toolchain" \
        && ( -n "$pool_job" || ( -d "$probe_target/$triple" && ! -L "$probe_target/$triple" \
          && -n "$(ls -A "$probe_target/$triple" 2>/dev/null)" ) ) ]]; then
    echo hit
  else
    echo miss
  fi
}

restore() {
  if ! usable_disk; then
    echo "warm target: miss (no sticky disk mounted at $disk); cold build"
    return 0
  fi
  pool_room || { echo "warm target: cold build"; return 0; }
  # A probe miss can leave a nonempty tree (an old toolchain or an interrupted record).
  # Prefer the fallback restored into this checkout, then link and record it normally.
  # Returning early because both exist would leave every later job cold as well.
  if pool_disk && [[ -d "$link" && ! -L "$link" ]]; then
    rm -rf "$target"
    mv "$link" "$target"
    # An exact R2 hit's key carries this toolchain stamp, so its objects are this toolchain's;
    # a prefix hit may be another toolchain's: no stamp, so the check below empties it.
    if [[ -n "$toolchain" && "${MACHINE_CHANNEL_WARM_SEED_EXACT:-}" == true ]]; then
      printf '%s' "$toolchain" > "$toolchain_record"
    fi
    echo "warm target: seeded $disk from the restored cmux-tui/target"
  fi
  if [[ -e "$link" || -L "$link" ]]; then
    echo "warm target: miss ($link already exists); cold build"
    return 0
  fi
  mkdir -p "$target"
  if [[ -n "$pool_job" && "$target" != "$pool_seed" && -d "$pool_seed" && -z "$(ls -A "$target")" ]]; then
    if seed_lock_acquire; then
      if cp -a --reflink=always "$pool_seed/." "$target/" 2>/dev/null; then
        echo "warm target: cloned the persistent seed into this job's private target"
      else
        rm -rf "$target"
        mkdir -p "$target"
        echo "warm target: seed reflink unavailable; building this job cold"
      fi
      seed_lock_release
    else
      echo "warm target: seed lock unavailable; building this job cold" >&2
    fi
  fi
  pool_disk || mkdir -p "$disk/cargo-registry"
  if [[ -n "$toolchain" && -n "$(ls -A "$target")" ]]; then
    local recorded=""
    [[ -f "$toolchain_record" && ! -L "$toolchain_record" ]] && recorded="$(head -c 4096 "$toolchain_record")"
    if [[ "$recorded" != "$toolchain" ]]; then
      echo "warm target: miss (toolchain changed: '${recorded:-none recorded}' -> '$toolchain'); emptying the disk"
      rm -rf "$target"
      mkdir -p "$target"
    fi
  fi
  if [[ -f "$source_record" && ! -L "$source_record" ]]; then
    echo "warm target: hit, built from $(head -c 40 "$source_record" | tr -cd '0-9a-f')"
  else
    echo "warm target: miss (empty sticky disk); cold build"
  fi
  # A pool runner keeps HOME, so its registry is warm where it is: linking it into the slot's tree
  # left ~/.cargo/registry a link for every later job on the slot, whatever its workflow, and
  # rust-cache saved that link (entry v0-rust-cmux-tui-acpmux-tests-ad0a7f2f..., saved on
  # cmux-runner-pool-w4a-0079-2). On a fresh runner the restore made a link to a path that host
  # lacks, and cargo's first call failed: "failed to create directory
  # ~/.cargo/registry/cache/index.crates.io-...: File exists (os error 17)" (acpmux tests, jobs
  # 140850174447 and 140851740236, 2026-11-28). A link an earlier job left goes back to a directory.
  if pool_disk; then
    if [[ -L "$registry" ]]; then
      local kept="$disk/cargo-registry"
      rm -f "$registry"
      mkdir -p "$registry"
      [[ ! -d "$kept" ]] || copy_without_overwriting "$kept/." "$registry/"
      rm -rf "$kept"
      echo "warm target: $registry was a link into the pool tree; made a directory again"
    fi
    ln -s "$target" "$link"
    python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" restore "$repo" "$manifest"
    echo "warm target: $(du -sxh "$target" | cut -f1) of build output; crates stay in $registry"
    return 0
  fi
  # Crates fetched before this step (cargo install) join the disk's registry.
  if [[ -d "$registry" && ! -L "$registry" ]]; then
    copy_without_overwriting "$registry/." "$disk/cargo-registry/"
    rm -rf "$registry"
  fi
  mkdir -p "$(dirname "$registry")"
  [[ -L "$registry" ]] || ln -s "$disk/cargo-registry" "$registry"
  ln -s "$target" "$link"
  python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" restore "$repo" "$manifest"
  echo "warm target: $(du -sxh "$target" | cut -f1) of build output, $(du -sxh "$disk/cargo-registry" | cut -f1) of crates"
}

record() {
  if [[ "$(readlink "$link" 2>/dev/null || true)" != "$target" ]]; then
    echo "warm target: $link is not linked to the sticky disk; nothing to record"
    return 0
  fi
  # The disk's real size bounds the bound: at most 80% of the filesystem (df), so a smaller
  # disk than measured never fills. Printed with the largest entries, so growth is attributable.
  local bound=$max_bytes disk_bytes prune="$repo/scripts/blacksmith-testbox-target-prune.sh"
  ! pool_disk || ((pool_max_bytes >= bound)) || bound=$pool_max_bytes
  disk_bytes="$(df_bytes size "$disk")" || disk_bytes=""
  if [[ -n "$disk_bytes" ]] && ((disk_bytes > 0 && disk_bytes * 8 / 10 < bound)); then
    bound=$((disk_bytes * 8 / 10))
  fi
  local disk_df
  if disk_df="$(df -B1 --output=size,used,avail "$disk" 2>/dev/null)"; then
    printf '%s\n' "$disk_df" | sed 's/^/warm target: disk /'
  else
    df -k "$disk" 2>/dev/null | sed 's/^/warm target: disk /' || true
  fi
  echo "warm target: prune bound $bound bytes (configured $max_bytes, disk ${disk_bytes:-unknown})"
  du -xB1 -d 2 "$target" 2>/dev/null | sort -rn | sed -n '2,9p' | sed "s#$target/##; s/^/warm target: largest /" || true
  # Keep the triple this leg built (3 = the prune's default stale days, then the kept entry):
  # the next leg's group 1 starts from it. "Stage binary" has already copied its binaries
  # (this runs in "Record the warm target", after it), so when the triple alone is still
  # over the bound a second pass may remove it too: the disk stays bounded, the next leg
  # rebuilds it, and nothing this job still reads is gone. This is the only prune: restore
  # never prunes, so a build never starts by removing warm output it would use.
  bash "$repo/scripts/ci/timeout.sh" 600 bash "$prune" "$target" "$bound" 3 "$triple" \
    || echo "warning: prune failed; recording as is" >&2
  if (( $(du_bytes "$target") > bound )); then
    bash "$repo/scripts/ci/timeout.sh" 600 bash "$prune" "$target" "$bound" \
      || echo "warning: prune failed; recording as is" >&2
  fi
  rm -f "$source_record"
  python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" record "$repo" "$manifest"
  rm -f "$toolchain_record"
  [[ -z "$toolchain" ]] || printf '%s' "$toolchain" > "$toolchain_record"
  git -C "$repo" rev-parse HEAD > "$source_record"
  if [[ -n "$pool_job" && "$target" != "$pool_seed" ]]; then
    if seed_lock_acquire; then
      seed_tmp="$pool_base/.target-seed.$$.$RANDOM"
      seed_link="$pool_base/.target-link.$$.$RANDOM"
      rm -rf "$seed_tmp" "$seed_link"
      if cp -a --reflink=always "$target" "$seed_tmp" 2>/dev/null; then
        # Keep the seed behind a symlink so promotion is one rename of the pointer. A
        # historical directory is moved aside once before the pointer is installed.
        ln -s "$(basename "$seed_tmp")" "$seed_link"
        if [[ -d "$pool_seed" && ! -L "$pool_seed" ]]; then
          mv "$pool_seed" "$pool_base/.target-seed-legacy.$$.$RANDOM"
        fi
        python3 -I -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "$seed_link" "$pool_seed"
        for old in "$pool_base"/.target-seed-*; do
          [[ "$old" == "$seed_tmp" || "$old" == "$pool_seed" || "$old" == "$seed_link" ]] || rm -rf -- "$old"
        done
        echo "warm target: promoted this private job target to the persistent seed"
      else
        rm -rf "$seed_tmp"
        rm -f "$seed_link"
        echo "warning: could not promote the private job target to the persistent seed" >&2
      fi
      seed_lock_release
    else
      echo "warning: seed lock unavailable; could not promote the private job target to the persistent seed" >&2
    fi
  fi
  echo "warm target: recorded $(du -sxh "$target" | cut -f1) of build output for $(cat "$source_record")"
}

# Last in the job, after every step that reads cmux-tui/target: a pool tree on a host short of
# disk goes, with the link that now points at nothing.
release() {
  pool_disk || return 0
  if [[ -n "$pool_job" && "$disk" != "$pool_base" ]]; then
    [[ "$(readlink "$link" 2>/dev/null || true)" != "$target" ]] || rm -f "$link"
    rm -rf "$disk"
    echo "warm target: removed this job's private target after recording"
    return 0
  fi
  if ! pool_room; then
    [[ "$(readlink "$link" 2>/dev/null || true)" != "$target" ]] || rm -f "$link"
    echo "warm target: pool tree removed at the end of the job (host short of disk)"
  fi
}

"$command"
