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
    log "could not mount $(basename "$dmg")"
    return 1
  fi
  mounted_app="$(find "$mountpoint" -maxdepth 1 -name '*.app' -type d -print -quit)"
  if [[ -n "$mounted_app" ]]; then
    dest="$work_dir/apps/$index/$(basename "$mounted_app")"
    mkdir -p "$(dirname "$dest")"
    if ditto "$mounted_app" "$dest"; then
      printf '%s\n' "$dest" > "$work_dir/app.$index"
    else
      log "could not copy the app out of $(basename "$dmg")"
    fi
  fi
  # Detach now: only the copy is diffed, and a run stopped mid-diff (background_build.py stop: SIGTERM, then
  # SIGKILL 2 s later) must not leave images mounted for the EXIT trap to race.
  hdiutil detach "$mountpoint" -quiet >/dev/null 2>&1 || true
  [[ -f "$work_dir/app.$index" ]]
}
# The extracted app of image N, or nothing when it had none.
extracted_app() { cat "$work_dir/app.$1" 2>/dev/null; }

# plist-exists: every caller accepts only a number (^[0-9]+$), so PlistBuddy's missing-file message is never a version
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }

# Image 0 is the new archive; 1.. are the earlier builds generate_appcast will diff from.
# When SPARKLE_NEW_APP_DIR points at the already-stapled .app on local disk, clone it directly
# into $work_dir/apps/0 instead of mounting and ditto-ing the new DMG (~20-27 s saved and lets
# delta construction overlap Round 2 outer-DMG notarization).
images=("$NEW_ARCHIVE")
for dmg in "$ARCHIVES_DIR"/*.dmg; do
  [[ -f "$dmg" && "$dmg" != "$NEW_ARCHIVE" ]] || continue
  [[ "$(basename "$dmg")" != "$(basename "$NEW_ARCHIVE")" ]] || continue
  images+=("$dmg")
done
extracting=()
if [[ -n "${SPARKLE_NEW_APP_DIR:-}" && -d "$SPARKLE_NEW_APP_DIR" && -f "$SPARKLE_NEW_APP_DIR/Contents/Info.plist" ]]; then
  (
    dest="$work_dir/apps/0/$(basename "$SPARKLE_NEW_APP_DIR")"
    mkdir -p "$(dirname "$dest")"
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
new_version="$(plist_value "$new_app/Contents/Info.plist" CFBundleVersion)"
if ! [[ "$new_version" =~ ^[0-9]+$ ]]; then
  log "new build version '${new_version}' is not numeric; generate_appcast will create deltas"
  exit 0
fi
app_base_name="$(basename "$new_app" .app)"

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
      log "built $(basename "${outputs[$index]}")"
    else
      rm -f "${outputs[$index]}"
      log "failed to build $(basename "${outputs[$index]}"); generate_appcast will create it"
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
      log "built $(basename "${outputs[$index]}")"
    else
      rm -f "${outputs[$index]}"
      log "failed to build $(basename "${outputs[$index]}"); generate_appcast will create it"
    fi
  done
  pids=()
  outputs=()
}
started="$(date +%s)"
while IFS= read -r entry; do
  old_version="${entry%% *}"
  old_app="${entry#* }"
  framework_version="$(plist_value "$old_app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist" CFBundleVersion)"
  if ! [[ "$framework_version" =~ ^[0-9]+$ ]] || [[ "$framework_version" -lt 2041 ]]; then
    log "build $old_version ships Sparkle framework '${framework_version}'; leaving its delta to generate_appcast"
    continue
  fi
  delta="$ARCHIVES_DIR/${app_base_name}${new_version}-${old_version}.delta"
  if [[ -e "$delta" ]]; then
    continue
  fi
  wait_for_slot
  (
    staging="$work_dir/${new_version}-${old_version}.delta"
    applied="$work_dir/applied-${old_version}/$(basename "$new_app")"
    mkdir -p "$(dirname "$applied")"
    "$BINARY_DELTA" create "$old_app" "$new_app" "$staging" ${compression_args[@]+"${compression_args[@]}"} || exit 1
    "$BINARY_DELTA" apply "$old_app" "$applied" "$staging" || exit 1
    rm -rf "$(dirname "$applied")"
    mv "$staging" "$delta"
  ) &
  pids+=("$!")
  outputs+=("$delta")
done < <(printf '%s\n' ${candidates[@]+"${candidates[@]}"} | sort -rn | awk '!seen[$1]++' | head -n "$MAX_DELTAS")
wait_started
log "built ${built} delta(s) in $(( $(date +%s) - started ))s"
exit 0
