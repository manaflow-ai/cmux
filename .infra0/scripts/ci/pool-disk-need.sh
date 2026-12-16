#!/usr/bin/env bash
# A cmux-tui package leg's disk need on a cmux-runner-pool VM, asked of the VM before the build starts.
#
# usage: scripts/ci/pool-disk-need.sh NEED_GIB
#        scripts/ci/pool-disk-need.sh --r2 HEADROOM_GIB KEY [RESTORE_PREFIX...]
#
# Why: the pool admits a job on one job's need, 17 GiB (/opt/cmux-disk-floor.sh from cmuxterm-hq
# skills/infra/linux-runner-pool/pool.sh, admission.LinuxPoolJobNeedBytes), measured on swift checks and
# dev builds. A fat-LTO package leg is about twice that: every cargo group (scripts/ci/cargo-groups.sh)
# has its own target dir, and the aarch64-apple-darwin target alone is ~39 GB (parent lane's measurement,
# cmux#57987). On a 200 GB VM packed with 4 runners the leg ran the disk to zero mid-build and the runner
# died writing its own log: cmux-tui-artifacts run 45770293904, job 139741483015 (2026-11-26 06:45Z,
# cmux-runner-pool-w3c-0150-2, in "Build cmux-tui (Linux cross)"): "System.IO.IOException: No space left
# on device : '/home/runner2/actions-runner/_diag/Worker_...log'", with no under-the-floor warning from
# the job-started hook; job 139585424767 (11-26 00:07Z, runner3) and others the same.
#
# What: when the disk holds less than NEED_GIB, run the VM's own disk-floor hook in line with this leg's
# need (CMUX_DISK_JOB_BYTES, CMUX_DISK_FLOOR_BYTES): it prunes trash, logs, docker, every runner's sccache
# and idle runners' caches and checkouts, then this runner's caches, within CMUX_DISK_START_WAIT (180 s
# here), and never touches another runner's live job. Run it before anything restores into this runner's
# caches (the R2 registry restore). Still short: a ::warning:: with the numbers, and the hook has named
# what holds the disk in this log. Never fails the leg; off a pool VM (no hook) it only prints df.
#
# On a pool VM it also declares the need, whether or not the disk holds it now: NEED_GIB in bytes goes to
# ~/.cmux-job-disk-need (CMUX_JOB_NEED_FILE), which the VM's meter reads for as long as this job runs (cmuxterm-hq
# pool.sh job_disk). Before, a check that passed said nothing more: the meter's disk guard and packer charged this leg
# one 17 GiB job, so another runner took a job beside it and the two filled the disk. cmux job 140998370954 (run
# 46151055654, cmux-runner-pool-e5c-0210-2, 2026-11-28 13:47Z) passed "45 GiB: ok" in 0 s and died 3 min later in
# "Restore the workspace delta from R2", "No space left on device" on /home/runner2/actions-runner/_diag.
# scripts/ci/tests/pool-disk-need.test.sh.
#
# --r2: the need measured from the R2 object the next restore fetches, asked right before that restore. Why: a
# declared need is a guess and the object grows. cmux-tui-artifacts run 48855745452 (2026-12-11): a thin leg declared
# 20 GiB, the VM had ~17 GiB free after its in-line clean (a warning, as above), and "Restore the workspace delta from
# R2" fetched a 5.36 GB archive that unpacks to ~3x that beside it; the job died "No space left on device" and read as
# a red build. cmuxterm-hq docs/handbook/disk-guard-stops-before-it-reclaims.md (2026-11-28) is the same class.
# What: HEAD the object restore would take (r2-cache.sh's order: KEY, then each prefix's latest/ pointer), need =
# size x (1 + CMUX_R2_EXPANSION, 3) + HEADROOM_GIB. Short: the same in-line clean; still short, end the job now as the
# VM's failure, not the commit's: an ::error:: titled pool-disk-short (scripts/ci/cmux_tui_artifacts_retry.py reruns
# it on another VM, classify_failures.py reads "No space left on device" as the machine's) and exit 75. A size it
# cannot read, or no hook (not a pool VM), never ends the job. The plain NEED_GIB form still only warns.
set -uo pipefail

if [[ "${1:-}" == "--r2" ]]; then
  r2=1
  headroom_gib="${2:-}"
  r2_key="${3:-}"
  [[ "$headroom_gib" =~ ^[0-9]+$ && "$r2_key" =~ ^[A-Za-z0-9._-]+$ ]] || {
    echo "usage: $0 --r2 HEADROOM_GIB KEY [RESTORE_PREFIX...]" >&2; exit 2; }
  shift 3
  r2_prefixes=("$@")
  expansion="${CMUX_R2_EXPANSION:-3}"
  [[ "$expansion" =~ ^[0-9]+$ ]] || expansion=3
  r2_base="${CI_CACHE_R2_PUBLIC_URL:-}"
  r2_base="${r2_base%/}/v1/${CI_CACHE_R2_NAMESPACE:-${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}}"
  object_bytes() { # <key>: the archive's size, as r2-cache.sh restore_key would fetch it
    local ext len
    for ext in tar.zst tar.gz; do
      [[ "$ext" == tar.gz ]] || command -v zstd >/dev/null 2>&1 || continue
      len="$(curl --fail --silent --head --location --max-time 15 "$r2_base/objects/$1.$ext" 2>/dev/null \
        | tr -d '\r' | awk 'tolower($1) == "content-length:" {n = $2} END {print n}')"
      [[ "$len" =~ ^[0-9]+$ ]] && ((len > 0)) && { echo "$len"; return 0; }
    done
    return 1
  }
  archive="" archive_key=""
  if [[ -n "${CI_CACHE_R2_PUBLIC_URL:-}" ]]; then
    if archive="$(object_bytes "$r2_key")"; then
      archive_key="$r2_key"
    else
      archive=""
      for prefix in ${r2_prefixes[@]+"${r2_prefixes[@]}"}; do
        [[ "$prefix" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        matched="$(curl --fail --silent --location --max-time 15 "$r2_base/latest/$prefix" 2>/dev/null \
          | head -c 512 | tr -d '[:space:]')"
        [[ "$matched" =~ ^[A-Za-z0-9._-]+$ && "$matched" == "$prefix"* ]] || continue
        if archive="$(object_bytes "$matched")"; then archive_key="$matched"; break; fi
        archive=""
      done
    fi
  fi
  if [[ -z "$archive" ]]; then
    echo "pool disk: no R2 object size for $r2_key (or its prefixes); not checked"
    exit 0
  fi
  need=$((archive * (1 + expansion) + (headroom_gib << 30)))
  need_gib=$(((need + (1 << 30) - 1) >> 30))
  echo "pool disk: $archive_key is $archive bytes; x$((1 + expansion)) + ${headroom_gib} GiB headroom = ${need_gib} GiB"
else
  r2=0
  need_gib="${1:-}"
  [[ "$need_gib" =~ ^[0-9]+$ ]] || { echo "usage: $0 NEED_GIB" >&2; exit 2; }
  need=$((need_gib << 30))
fi

hook="${CMUX_DISK_FLOOR_HOOK:-/opt/cmux-disk-floor.sh}"
disk="${CMUX_DISK_PATH:-/}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

avail_for() { df -B1 --output=avail "$1" 2>/dev/null | tail -n 1 | tr -d ' '; }
avail() { avail_for "$disk"; }
gib() { awk -v b="$1" 'BEGIN {printf "%.1f", b / 1073741824}'; }

# r2-cache.sh downloads its archive under TMPDIR and stages the unpack beside the restore directory. A
# runner can have a roomy root filesystem while either of those paths is a small or exhausted mount. Group
# both reservations by the filesystem reported for the actual path so one filesystem is not charged twice
# and a different filesystem cannot hide its own shortfall.
filesystem_for() {
  local path="$1" source
  while :; do
    source="$(df -P "$path" 2>/dev/null | awk 'NR == 2 {print $1}')"
    [[ -n "$source" ]] && { printf '%s\n' "$source"; return 0; }
    [[ "$path" == / ]] && break
    path="${path%/*}"
    [[ -n "$path" ]] || path=/
  done
  printf '%s\n' "$1"
}

declare -a r2_group_labels=() r2_group_paths=() r2_group_needs=() r2_group_free=() r2_group_sources=()
r2_short=0
r2_short_detail=""

r2_add_group() {
  local label="$1" path="$2" required="$3" source i bytes
  bytes="$(avail_for "$path")"
  [[ "$bytes" =~ ^[0-9]+$ ]] || return 0
  source="$(filesystem_for "$path")"
  for i in "${!r2_group_sources[@]}"; do
    if [[ "${r2_group_sources[$i]}" == "$source" ]]; then
      r2_group_labels[$i]="${r2_group_labels[$i]} + $label"
      r2_group_paths[$i]="${r2_group_paths[$i]}|$path"
      r2_group_needs[$i]=$((r2_group_needs[i] + required))
      return 0
    fi
  done
  r2_group_sources+=("$source")
  r2_group_labels+=("$label")
  r2_group_paths+=("$path")
  r2_group_needs+=("$required")
  r2_group_free+=("$bytes")
}

r2_check_groups() {
  local i path bytes required label
  r2_short=0
  r2_short_detail=""
  for i in "${!r2_group_sources[@]}"; do
    path="${r2_group_paths[$i]%%|*}"
    bytes="$(avail_for "$path")"
    required="${r2_group_needs[$i]}"
    label="${r2_group_labels[$i]}"
    if [[ "$bytes" =~ ^[0-9]+$ ]]; then
      r2_group_free[$i]="$bytes"
      echo "pool disk: R2 $label filesystem has $(gib "$bytes") GiB free; restore needs $(gib "$required") GiB"
      if ((bytes < required)); then
        r2_short=1
        r2_short_detail+="; R2 $label has $(gib "$bytes") GiB free, needs $(gib "$required") GiB"
      fi
    else
      echo "pool disk: R2 $label filesystem space unreadable; not checked"
    fi
  done
}

# Report the filesystems the job writes, not just the host reclamation target.
# These readings are advisory: df can still report backing space, not a slot quota.
report_job_disk() {
  local label="$1" path="$2" bytes inodes
  [ -n "$path" ] || return 0
  bytes="$(df -B1 --output=avail -- "$path" 2>/dev/null | tail -n 1 | tr -d ' ')"
  inodes="$(df --output=iavail -- "$path" 2>/dev/null | tail -n 1 | tr -d ' ')"
  if [[ ! "$bytes" =~ ^[0-9]+$ ]]; then
    echo "pool disk: $label space unreadable"
    return 0
  fi
  [[ "$inodes" =~ ^[0-9]+$ ]] || inodes=unknown
  echo "pool disk: $label $(gib "$bytes") GiB free, $inodes free inodes (filesystem view, not slot quota)"
  if [[ "$label" == workspace ]] && [[ "$free" =~ ^[0-9]+$ ]] && ((free >= need && bytes < need)); then
    echo "::warning::pool disk: workspace reports $(gib "$bytes") GiB free, below this leg's ${need_gib} GiB budget"
  fi
  if [[ "$inodes" == 0 ]] || ((bytes == 0)); then
    echo "::warning::pool disk: $label has no free bytes or inodes"
  fi
}
free="$(avail)"
report_job_disk workspace "${GITHUB_WORKSPACE:-$PWD}"
report_job_disk runner-temp "${RUNNER_TEMP:-}"
report_job_disk compiler-temp "${TMPDIR:-/tmp}"
[[ "$free" =~ ^[0-9]+$ ]] || { echo "pool disk: df $disk unreadable; not checked"; exit 0; }
if [[ ! -x "$hook" ]]; then
  echo "pool disk: $(gib "$free") GiB free on $disk, this leg needs ${need_gib} GiB (no $hook: not a pool VM)"
  exit 0
fi
need_file="${CMUX_JOB_NEED_FILE:-${HOME:-/nonexistent}/.cmux-job-disk-need}"
declared="$(cat "$need_file" 2>/dev/null)"
if ((r2)) && [[ "$declared" =~ ^[0-9]+$ ]] && ((declared >= need)); then
  echo "pool disk: this job's declared need ($(gib "$declared") GiB) already covers ${need_gib} GiB"
elif printf '%s\n' "$need" > "$need_file.tmp" 2>/dev/null && mv -f "$need_file.tmp" "$need_file" 2>/dev/null; then
  echo "pool disk: declared ${need_gib} GiB for this job to the VM's disk guard ($need_file)"
else
  rm -f "$need_file.tmp" 2>/dev/null
  echo "pool disk: could not declare ${need_gib} GiB ($need_file not writable); the guard charges this job 17 GiB"
fi
if ((free >= need)); then
  if (( !r2 )); then
    echo "pool disk: $(gib "$free") GiB free on $disk, this leg needs ${need_gib} GiB: ok"
    echo "pool disk: $(gib "$free") GiB free, need ${need_gib} GiB, ok" >> "$summary"
    exit 0
  fi
fi

if ((r2)); then
  # r2-cache.sh holds the downloaded archive and the extracted staging tree at the same time. The archive
  # reservation belongs on TMPDIR's filesystem; extraction gets the expansion plus headroom. An explicit
  # restore directory is available to callers whose cache is not under GITHUB_WORKSPACE.
  r2_archive_path="${TMPDIR:-/tmp}"
  r2_extract_path="${CMUX_R2_RESTORE_DIR:-${GITHUB_WORKSPACE:-$PWD}}"
  r2_add_group archive "$r2_archive_path" "$archive"
  r2_add_group extraction "$r2_extract_path" "$((archive * expansion + (headroom_gib << 30)))"
  r2_check_groups
  if (( !r2_short )); then
    line="pool disk: $(gib "$free") -> $(gib "$free") GiB free, need ${need_gib} GiB"
    echo "$line: ok"
    echo "$line, ok" >> "$summary"
    exit 0
  fi
  echo "pool disk: R2 restore filesystems are short for this leg; cleaning in line ($hook)"
else
  echo "pool disk: $(gib "$free") GiB free on $disk, under this leg's ${need_gib} GiB; cleaning in line ($hook)"
fi
t0=$SECONDS
wait_s="${CMUX_DISK_START_WAIT:-180}"
[[ "$wait_s" =~ ^[0-9]+$ ]] || wait_s=180
CMUX_DISK_JOB_BYTES="$need" CMUX_DISK_FLOOR_BYTES="$need" CMUX_DISK_START_WAIT="$wait_s" \
  CMUX_DISK_PATH="$disk" bash "$(dirname "${BASH_SOURCE[0]}")/timeout.sh" --kill-after=5 "$((wait_s + 30))" "$hook" started || true
after="$(avail)"
[[ "$after" =~ ^[0-9]+$ ]] || after=0
line="pool disk: $(gib "$free") -> $(gib "$after") GiB free in $((SECONDS - t0)) s, need ${need_gib} GiB"
if ((r2)); then
  r2_check_groups
fi
if { (( !r2 )) && ((after >= need)); } || { ((r2)) && (( !r2_short )); }; then
  echo "$line: ok"
  echo "$line, ok" >> "$summary"
elif ((r2)); then
  echo "::error title=pool-disk-short::cmux-runner-pool: $(hostname -s 2>/dev/null) $line for $archive_key${r2_short_detail}; its restore would die \"No space left on device\": ending this job as the VM's failure, not the commit's, to run again on a VM with room (scripts/ci/pool-disk-need.sh --r2)"
  echo "$line, short: ended as the VM's failure" >> "$summary"
  exit 75
else
  echo "::warning::cmux-runner-pool: $(hostname -s 2>/dev/null) $line; this leg may die \"No space left on device\" (scripts/ci/pool-disk-need.sh)"
  echo "$line, short" >> "$summary"
fi
exit 0
