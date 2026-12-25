#!/usr/bin/env bash
# Create generate_appcast's delta files concurrently, before it runs.
#
#   scripts/prebuild_sparkle_deltas.sh <BinaryDelta> <archives-dir> <new-archive.dmg> <max-deltas>
#
# generate_appcast creates each delta in turn (about two minutes apiece for a
# universal nightly) and reuses any delta file that already exists under its
# own name, "<app name><new version>-<old version>.delta" in <archives-dir>.
# This script builds those files in parallel with the same Sparkle release's
# BinaryDelta and the same parameters generate_appcast would pick: format 4
# (the default, which generate_appcast selects for old apps whose Sparkle
# framework version is at least 2041) and SPARKLE_DELTA_COMPRESSION (default
# lzfse, ~2.8x faster create and ~3x faster apply than lzma). Like
# generate_appcast, it keeps a delta only after applying it to the old app
# succeeds; BinaryDelta apply checks the result against the new tree's hash.
#
# BinaryDelta holds every changed file in memory while it diffs: 5.8 GB peak for
# a nightly-next arm64 app, whose 270 MB Chromium framework is re-signed (so
# changed) in every build. Deltas therefore run SPARKLE_DELTA_JOBS at a time,
# by default one per 6 GiB of RAM (one on a 7 GB hosted runner), never more
# than the CPU count.
#
# Best effort: it always exits 0. A delta it skips or fails to build is left
# to generate_appcast, which then creates it exactly as before.
set -uo pipefail

if [[ $# -ne 4 ]]; then
  sed -n '2,4p' "$0" >&2
  exit 2
fi
BINARY_DELTA="$1"
ARCHIVES_DIR="$2"
NEW_ARCHIVE="$3"
MAX_DELTAS="$4"

log() { echo "prebuild-deltas: $*"; }

if [[ ! -x "$BINARY_DELTA" ]]; then
  log "BinaryDelta not found at $BINARY_DELTA; generate_appcast will create deltas"
  exit 0
fi
if ! [[ "$MAX_DELTAS" =~ ^[0-9]+$ ]] || [[ "$MAX_DELTAS" -eq 0 ]]; then
  exit 0
fi

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-prebuild-deltas.XXXXXX")"
cleanup() {
  local mount
  # Every image is mounted at $work_dir/mount.N; one an extraction left attached (a run stopped mid-copy) is
  # detached here. Detaching a directory that is not mounted fails, which is ignored.
  for mount in "$work_dir"/mount.*; do
    [[ -d "$mount" ]] || continue
    hdiutil detach "$mount" -quiet >/dev/null 2>&1 || hdiutil detach "$mount" -force -quiet >/dev/null 2>&1 || true
  done
  rm -rf "$work_dir"
}
trap cleanup EXIT

# Copy the one .app at the root of image N to $work_dir/apps/N/ on local disk; its path goes to
# $work_dir/app.N. generate_appcast diffs local copies too. BinaryDelta walks directories in file system
# order, and a mounted image orders entries differently from the runner's disk, so diffing the mount directly
# yields a different (equally valid) delta. Diffing copies reproduces generate_appcast's bytes exactly.
#
# The new archive and every earlier one are extracted at once. Each is a checksum-verified attach and a ditto
# of an 800 MB app, about 24 s apiece one after another (four were 96 s of the prebuild, which the nightly's
# feed waits on), against 27 s for all of them at once on an Apple Silicon Mac (2026-12-05).
extract_app() {
  local index="$1" dmg="$2" mountpoint mounted_app dest
  mountpoint="$work_dir/mount.$index"
  mkdir -p "$mountpoint"
  if ! hdiutil attach "$dmg" -nobrowse -readonly -noautoopen -mountpoint "$mountpoint" -quiet >/dev/null 2>&1; then
    log "could not mount ${dmg##*/}"
    return 1
  fi
  mounted_app=""
  for _cand in "$mountpoint"/*.app; do
    if [[ -d "$_cand" ]]; then
      mounted_app="$_cand"
      break
    fi
  done
  if [[ -n "$mounted_app" ]]; then
    dest="$work_dir/apps/$index/${mounted_app##*/}"
    mkdir -p "${dest%/*}"
    if ditto "$mounted_app" "$dest"; then
      printf '%s\n' "$dest" > "$work_dir/app.$index"
    else
      log "could not copy the app out of ${dmg##*/}"
    fi
  fi
  # Detach now: only the copy is diffed, and a run stopped mid-diff (background_build.py stop: SIGTERM, then
  # SIGKILL 2 s later) must not leave images mounted for the EXIT trap to race.
  hdiutil detach "$mountpoint" -quiet >/dev/null 2>&1 || true
  [[ -f "$work_dir/app.$index" ]]
}
# The extracted app of image N, or nothing when it had none.
extracted_app() { [[ -f "$work_dir/app.$1" ]] && printf '%s\n' "$(<"$work_dir/app.$1")"; }

# plist-exists: every caller accepts only a number (^[0-9]+$), so PlistBuddy's missing-file message is never a version
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }

# Image 0 is the new archive; 1.. are the earlier builds generate_appcast will diff from.
# When SPARKLE_NEW_APP_DIR points at the already-stapled .app on local disk, clone it directly
# into $work_dir/apps/0 instead of mounting and ditto-ing the new DMG (~20-27 s saved and lets
# delta construction overlap Round 2 outer-DMG notarization).
images=("$NEW_ARCHIVE")
new_archive_name="${NEW_ARCHIVE##*/}"
for dmg in "$ARCHIVES_DIR"/*.dmg; do
  [[ -f "$dmg" && "$dmg" != "$NEW_ARCHIVE" ]] || continue
  [[ "${dmg##*/}" != "$new_archive_name" ]] || continue
  images+=("$dmg")
done
extracting=()
if [[ -n "${SPARKLE_NEW_APP_DIR:-}" && -d "$SPARKLE_NEW_APP_DIR" && -f "$SPARKLE_NEW_APP_DIR/Contents/Info.plist" ]]; then
  (
    local_app="${SPARKLE_NEW_APP_DIR%/}"
    dest="$work_dir/apps/0/${local_app##*/}"
    mkdir -p "${dest%/*}"
    if cp -c -R "$SPARKLE_NEW_APP_DIR" "$dest" 2>/dev/null || ditto "$SPARKLE_NEW_APP_DIR" "$dest"; then
      printf '%s\n' "$dest" > "$work_dir/app.0"
    else
      log "could not copy local app from $SPARKLE_NEW_APP_DIR"
    fi
  ) &
  extracting+=("$!")
  start_index=1
else
  start_index=0
fi
for index in "${!images[@]}"; do
  (( index >= start_index )) || continue
  extract_app "$index" "${images[$index]}" &
  extracting+=("$!")
done
for pid in "${extracting[@]}"; do wait "$pid" || true; done

new_app="$(extracted_app 0)"
if [[ -z "$new_app" ]]; then
  log "new archive has no app; generate_appcast will create deltas"
  exit 0
fi
new_app_name="${new_app##*/}"
app_base_name="${new_app_name%.app}"

# Resolve new_version, older candidate apps, descending dedup + MAX_DELTAS slice,
# and Sparkle framework version in one plistlib pass (falls back to PlistBuddy
# when tests define a shell-function mock for /usr/libexec/PlistBuddy).
selected_entries=()
if [[ "$(type -t /usr/libexec/PlistBuddy 2>/dev/null || true)" != "function" ]]; then
  plan_rc=0
  plan_out="$(python3 -I - "$work_dir" "${#images[@]}" "$MAX_DELTAS" <<'PY'
import os, plistlib, sys

work_dir, image_count, max_deltas = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])


def read_app_path(idx: int) -> str:
    p = os.path.join(work_dir, f"app.{idx}")
    try:
        with open(p, "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def read_bundle_version(plist_path: str) -> str:
    try:
        with open(plist_path, "rb") as f:
            data = plistlib.load(f)
        val = data.get("CFBundleVersion", "")
        return "" if val is None else str(val)
    except Exception:
        return ""


new_app = read_app_path(0)
new_ver_s = read_bundle_version(os.path.join(new_app, "Contents", "Info.plist"))
if not new_ver_s.isdigit():
    print(f"LOG\tnew build version '{new_ver_s}' is not numeric; generate_appcast will create deltas")
    sys.exit(10)
new_ver = int(new_ver_s)

cands = []
for idx in range(1, image_count):
    old_app = read_app_path(idx)
    if not old_app:
        continue
    old_ver_s = read_bundle_version(os.path.join(old_app, "Contents", "Info.plist"))
    if not old_ver_s.isdigit():
        continue
    old_ver = int(old_ver_s)
    if old_ver >= new_ver:
        continue
    cands.append((old_ver, old_ver_s, old_app))

if not cands:
    print("LOG\tno older builds to diff from")
    sys.exit(10)

cands.sort(key=lambda item: item[0], reverse=True)
seen = set()
picked = []
for old_ver, old_ver_s, old_app in cands:
    if old_ver_s in seen:
        continue
    seen.add(old_ver_s)
    picked.append((old_ver_s, old_app))
    if len(picked) >= max_deltas:
        break

print(f"NEW\t{new_ver_s}")
for old_ver_s, old_app in picked:
    fw_ver = read_bundle_version(
        os.path.join(old_app, "Contents", "Frameworks", "Sparkle.framework", "Resources", "Info.plist")
    )
    if not fw_ver.isdigit() or int(fw_ver) < 2041:
        print(f"LOG\tbuild {old_ver_s} ships Sparkle framework '{fw_ver}'; leaving its delta to generate_appcast")
        continue
    print(f"ENTRY\t{old_ver_s} {old_app}")
PY
)" || plan_rc=$?
  new_version=""
  while IFS=$'	' read -r _kind _rest; do
    case "$_kind" in
      LOG) log "$_rest" ;;
      NEW) new_version="$_rest" ;;
      ENTRY) selected_entries+=("$_rest") ;;
    esac
  done < <(printf '%s
' "$plan_out")
  if [[ "$plan_rc" -eq 10 ]]; then
    exit 0
  fi
  if [[ "$plan_rc" -ne 0 || -z "$new_version" ]]; then
    exit 0
  fi
else
  new_version="$(plist_value "$new_app/Contents/Info.plist" CFBundleVersion)"
  if ! [[ "$new_version" =~ ^[0-9]+$ ]]; then
    log "new build version '${new_version}' is not numeric; generate_appcast will create deltas"
    exit 0
  fi
  # Older builds, newest first, exactly the ones generate_appcast will diff from.
  candidates=()
  for index in "${!images[@]}"; do
    [[ "$index" -gt 0 ]] || continue
    old_app="$(extracted_app "$index")"
    [[ -n "$old_app" ]] || continue
    old_version="$(plist_value "$old_app/Contents/Info.plist" CFBundleVersion)"
    if ! [[ "$old_version" =~ ^[0-9]+$ ]] || [[ "$old_version" -ge "$new_version" ]]; then
      continue
    fi
    candidates+=("$old_version $old_app")
  done
  if [[ "${#candidates[@]}" -eq 0 ]]; then
    log "no older builds to diff from"
    exit 0
  fi
  while IFS= read -r entry; do
    old_version="${entry%% *}"
    old_app="${entry#* }"
    framework_version="$(plist_value "$old_app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist" CFBundleVersion)"
    if ! [[ "$framework_version" =~ ^[0-9]+$ ]] || [[ "$framework_version" -lt 2041 ]]; then
      log "build $old_version ships Sparkle framework '${framework_version}'; leaving its delta to generate_appcast"
      continue
    fi
    selected_entries+=("$entry")
  done < <(printf '%s\n' ${candidates[@]+"${candidates[@]}"} | sort -rn | awk '!seen[$1]++' | head -n "$MAX_DELTAS")
fi

jobs="${SPARKLE_DELTA_JOBS:-}"
if ! [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then
  jobs=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / (6 * 1024 * 1024 * 1024) ))
  cpus="$(sysctl -n hw.ncpu 2>/dev/null || echo 1)"
  (( jobs <= cpus )) || jobs="$cpus"
  (( jobs >= 1 )) || jobs=1
fi
compression="${SPARKLE_DELTA_COMPRESSION:-lzfse}"
case "$compression" in
  default|lzma|lzfse|lz4) ;;
  *)
    log "unsupported SPARKLE_DELTA_COMPRESSION '${compression}'; falling back to lzfse"
    compression="lzfse"
    ;;
esac
compression_args=()
if [[ "$compression" != "default" ]]; then
  compression_args=(--compression "$compression")
fi
log "building up to ${MAX_DELTAS} delta(s), ${jobs} at a time (${compression})"

pids=()
outputs=()
built=0
# Reap finished workers so a slow delta never blocks the next base from starting
# once another slot opens; bash 3.2 (macOS /bin/bash) has no `wait -n`.
reap_finished() {
  local index next_pids next_outputs
  next_pids=()
  next_outputs=()
  for index in ${pids[@]+"${!pids[@]}"}; do
    if kill -0 "${pids[$index]}" 2>/dev/null; then
      next_pids+=("${pids[$index]}")
      next_outputs+=("${outputs[$index]}")
      continue
    fi
    if wait "${pids[$index]}"; then
      built=$((built + 1))
      log "built ${outputs[$index]##*/}"
    else
      rm -f "${outputs[$index]}"
      log "failed to build ${outputs[$index]##*/}; generate_appcast will create it"
    fi
  done
  pids=(${next_pids[@]+"${next_pids[@]}"})
  outputs=(${next_outputs[@]+"${next_outputs[@]}"})
}
wait_for_slot() {
  while [[ "${#pids[@]}" -ge "$jobs" ]]; do
    reap_finished
    if [[ "${#pids[@]}" -ge "$jobs" ]]; then
      sleep 0.2
    fi
  done
}
wait_started() {
  local index
  for index in ${pids[@]+"${!pids[@]}"}; do
    if wait "${pids[$index]}"; then
      built=$((built + 1))
      log "built ${outputs[$index]##*/}"
    else
      rm -f "${outputs[$index]}"
      log "failed to build ${outputs[$index]##*/}; generate_appcast will create it"
    fi
  done
  pids=()
  outputs=()
}
started="$(date +%s)"
for entry in ${selected_entries[@]+"${selected_entries[@]}"}; do
  old_version="${entry%% *}"
  old_app="${entry#* }"
  delta="$ARCHIVES_DIR/${app_base_name}${new_version}-${old_version}.delta"
  if [[ -e "$delta" ]]; then
    continue
  fi
  wait_for_slot
  (
    staging="$work_dir/${new_version}-${old_version}.delta"
    applied_dir="$work_dir/applied-${old_version}"
    applied="$applied_dir/$new_app_name"
    mkdir -p "$applied_dir"
    "$BINARY_DELTA" create "$old_app" "$new_app" "$staging" ${compression_args[@]+"${compression_args[@]}"} || exit 1
    "$BINARY_DELTA" apply "$old_app" "$applied" "$staging" || exit 1
    rm -rf "$applied_dir"
    mv "$staging" "$delta"
  ) &
  pids+=("$!")
  outputs+=("$delta")
done
wait_started
log "built ${built} delta(s) in $(( $(date +%s) - started ))s"
exit 0
