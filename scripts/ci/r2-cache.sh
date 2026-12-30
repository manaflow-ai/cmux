#!/usr/bin/env bash
# Restore or save one cache directory in an R2 bucket.
#
#   r2-cache.sh restore <dir> <key> [<restore-prefix>...]
#   r2-cache.sh save    <dir> <key>
#
# Restores read a public URL and need no credentials, so any runner and any
# pull request can use them. Saves sign with the bucket's S3 credentials and
# run only in main-branch seed jobs. A restore never fails the job: every
# error is a miss.
#
# Layout under CI_CACHE_R2_PUBLIC_URL (and the same keys in the bucket):
#   v1/<os>-<arch>/objects/<key>.tar.zst|.tar.gz   the archived directory
#   v1/<os>-<arch>/latest/<prefix>                 newest key with that prefix
set -euo pipefail

mode="${1:-}"
dir="${2:-}"
key="${3:-}"
if [[ "$mode" != "restore" && "$mode" != "save" ]] || [[ -z "$dir" || -z "$key" ]]; then
  echo "usage: r2-cache.sh restore|save <dir> <key> [<restore-prefix>...]" >&2
  exit 2
fi
shift 3

# The step that started this restore. A step killed by its timeout-minutes takes only its own shell; this
# script, a child, kept unpacking and then swapped the cache into place while the job's next step was
# already building in it (cargo "failed to write .../target/debug/.fingerprint/...", batch run
# 46058976708: clippy and protocol IR jobs, restore timed out at 250 s, swap landed ~2 min into cargo).
started_under="$PPID"
step_alive() { # 0 while the shell that ran us is still our parent
  local parent
  parent="$(ps -o ppid= -p "$$" 2>/dev/null | tr -d ' ')" || return 1
  [[ "$parent" == "$started_under" ]] && kill -0 "$started_under" 2>/dev/null
}

valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
if ! valid_name "$key"; then
  echo "r2-cache: key has characters outside [A-Za-z0-9._-]: $key" >&2
  exit 2
fi
if [[ "$dir" == *$'\n'* ]]; then
  echo "r2-cache: one directory per call" >&2
  exit 2
fi
# Workflows pass `path: ~/.bun/install/cache` as actions/cache does, but the
# composite action hands it over as a quoted env value, so the shell never
# expands the tilde: saves warned "does not exist" and uploaded nothing, and
# every restore of those keys missed (and would have unpacked into ./~).
case "$dir" in
  "~") dir="$HOME" ;;
  "~/"*) dir="$HOME/${dir#\~/}" ;;
esac

# CI_CACHE_R2_NAMESPACE names a platform-independent cache (for example
# `any` for built web bundles that a Linux job saves and a Mac restores);
# otherwise the namespace is the runner's OS and architecture.
platform="${CI_CACHE_R2_NAMESPACE:-${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}}"
if ! valid_name "$platform"; then
  echo "r2-cache: namespace has characters outside [A-Za-z0-9._-]: $platform" >&2
  exit 2
fi
namespace="v1/$platform"
set_output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1=$2" >> "$GITHUB_OUTPUT"; fi; }

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lan_cache="$script_dir/lan_cache_fetch.py"
lan_cache_unavailable=0
restore_fetch_deadline=0
run_fetch() {
  # The same deadline covers all candidates, transports and curl's retries.
  # Let this shell keep ownership of temporary files and archive promotion.
  if (( restore_fetch_deadline == 0 )); then
    "$@"
    return
  fi
  local remaining=$((restore_fetch_deadline - SECONDS))
  (( remaining > 0 )) || return 124
  python3 "$script_dir/run_with_timeout.py" --timeout-seconds "$remaining" -- "$@"
}

fetch() { # <relative object path> <destination file>
  if (( restore_fetch_deadline > 0 && SECONDS >= restore_fetch_deadline )); then return 124; fi
  # An archive comes from the site's LAN cache host first, through the mini's glaeda broker: the minis
  # share one slow uplink, and the host fetches each object over it once. A miss there means the bucket
  # has none; anything else (no broker, host down) falls through to the bucket.
  if [[ "$1" == */objects/* ]] && [[ "${CMUX_LAN_CACHE:-1}" != "0" ]] && (( lan_cache_unavailable == 0 )) \
      && [[ -S "${CMUX_LAN_CACHE_SOCKET:-$HOME/.local/state/glaeda/lan-fetch/fetch.sock}" ]] \
      && command -v python3 >/dev/null 2>&1; then
    # The broker writes into a directory of its own, removed afterwards: a broker that answers late can
    # never touch the file the bucket download below writes.
    local lan_status=1 lan_dir
    if lan_dir="$(mktemp -d "${TMPDIR:-/tmp}/r2-cache-lan.XXXXXX")"; then
      lan_status=0
      run_fetch python3 "$lan_cache" "${CI_CACHE_R2_PUBLIC_URL%/}" "$1" "$lan_dir/object" || lan_status=$?
      if [[ "$lan_status" == 0 ]] && mv -f "$lan_dir/object" "$2"; then
        rm -rf "$lan_dir"
        return 0
      fi
      rm -rf "$lan_dir"
      [[ "$lan_status" == 3 ]] && return 22
      # Host unreachable, old broker, or timeout: skip redundant LAN retries on later extensions/prefixes.
      lan_cache_unavailable=1
    fi
  fi
  if [[ "$1" == */objects/* ]] && [[ -n "${CMUX_HOST_OBJECT_CACHE:-}" ]]; then
    local host_status=0
    host_fetch "$1" "$2" || host_status=$?
    [[ "$host_status" == 0 || "$host_status" == 22 ]] && return "$host_status"
  fi
  bucket_fetch "$1" "$2"
}

bucket_fetch() { # <relative object path> <destination file>
  # A download that stalls is cut and retried, not waited out. A 1 GiB daemon-tests target that came in 12 s on every
  # other run stalled on job 141276173202 (2026-11-29 08:05Z), held the caller's 420 s bound to its end, and the cold
  # build after it ran past the job's 65 minutes; the feat-cmux-next channel held another hour. Under 256 KiB/s for
  # R2_CACHE_STALL_S seconds (30) is a stall; curl's --retry treats the cut as transient and starts the object over.
  # Large objects (default >= 64 MiB, such as the 1.1 GiB deps + 3.75 GiB workspace clippy base seeds) use bounded
  # parallel HTTP Range curl streams with os.pwrite (matching multipart save's 6-way parallelism) when the server
  # advertises Accept-Ranges: bytes, falling back seamlessly to single-stream curl on any miss/error/small file.
  local url="${CI_CACHE_R2_PUBLIC_URL%/}/$1"
  local parts="${R2_CACHE_DOWNLOAD_PARTS:-6}"
  local parallel_fetch="$script_dir/r2_parallel_fetch.py"
  if [[ "$1" == */objects/* ]] && [[ "$parts" =~ ^[0-9]+$ ]] && (( parts > 1 )) \
      && [[ -f "$parallel_fetch" ]] && command -v python3 >/dev/null 2>&1; then
    local p_status=0
    run_fetch python3 -I "$parallel_fetch" "$url" "$2" "$parts" \
      "${R2_CACHE_PARALLEL_MIN_BYTES:-67108864}" \
      "${R2_CACHE_DOWNLOAD_PART_BYTES:-67108864}" \
      "${R2_CACHE_STALL_S:-30}" || p_status=$?
    if [[ "$p_status" == 0 && -s "$2" ]]; then
      return 0
    fi
    rm -f "$2"
    [[ "$p_status" == 124 ]] && return 124
  fi
  run_fetch curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
    --speed-limit 262144 --speed-time "${R2_CACHE_STALL_S:-30}" \
    --connect-timeout 15 --max-time 900 -o "$2" "$url"
}

# The host's object store (CMUX_HOST_OBJECT_CACHE, a directory every runner slot on the box shares; the runner
# pool sets it on an owned metal host when its metadata flag cmux-runner-pool-object-cache is on). Each object is
# downloaded once per host and every later restore on the box copies it at disk speed instead of crossing the
# internet again. Objects are write-once (save uploads only a key the bucket answers 404 for), so a whole local
# copy is the object. One fill per object at a time: the others wait on its lock and then read the copy.
# Returns 0 (DEST holds the object), 22 (the bucket has none) or 1 (the store is unusable: the caller downloads).
host_object_path() { # <relative object path>
  local bucket="${CI_CACHE_R2_PUBLIC_URL#*://}"
  bucket="${bucket%%/*}"
  valid_name "$bucket" || return 1
  printf '%s/%s/%s\n' "${CMUX_HOST_OBJECT_CACHE%/}" "$bucket" "$1"
}
host_fetch() { # <relative object path> <destination file>
  local path status=0
  [[ -d "$CMUX_HOST_OBJECT_CACHE" && -w "$CMUX_HOST_OBJECT_CACHE" ]] && command -v flock >/dev/null 2>&1 || return 1
  path="$(host_object_path "$1")" || return 1
  mkdir -p "$(dirname "$path")" 2>/dev/null || return 1
  # An empty file is a write that a hard stop cut short (docs/handbook pattern: a mirror borrowed with an empty
  # object fails every reader); it holds nothing, so it is never served.
  [[ -f "$path" && ! -s "$path" ]] && rm -f "$path"
  if [[ ! -s "$path" ]]; then
    exec {lock}>"$path.lock" 2>/dev/null || return 1  # bash32-parse: ok (the Linux runner pool's host store)
    local lock_wait=900
    if (( restore_fetch_deadline > 0 && restore_fetch_deadline - SECONDS < lock_wait )); then
      lock_wait=$((restore_fetch_deadline - SECONDS))
    fi
    if (( lock_wait <= 0 )) || ! flock -w "$lock_wait" "$lock"; then exec {lock}>&-; return 1; fi  # bash32-parse: ok (the Linux runner pool's host store)
    if [[ ! -s "$path" ]]; then
      local part="$path.part.$$"
      if bucket_fetch "$1" "$part" && [[ -s "$part" ]]; then
        mv -f "$part" "$path" || { rm -f "$part"; exec {lock}>&-; return 1; }  # bash32-parse: ok (the Linux runner pool's host store)
        echo "r2-cache: host store filled ${1##*/} ($(wc -c <"$path" | tr -d ' ') bytes)"
      else
        status=$?
        rm -f "$part"
        exec {lock}>&-  # bash32-parse: ok (the Linux runner pool's host store)
        [[ "$status" == 22 ]] && return 22
        return 1
      fi
    else
      echo "r2-cache: host store hit ${1##*/} (filled by another job while this one waited)"
    fi
    exec {lock}>&-  # bash32-parse: ok (the Linux runner pool's host store)
  else
    echo "r2-cache: host store hit ${1##*/}"
  fi
  touch -c "$path" 2>/dev/null # last use, for host_prune's LRU order
  host_materialize_readonly "$path" "$2" || return 1
  host_prune
  return 0
}
# Materialize an immutable host-store object for read-only unpack() with zero bytes
# copied: hardlink on same filesystem, else symlink across filesystems (avoids copying
# 4.87-21 GiB archives into $TMPDIR before streaming into zstd/tar).
host_materialize_readonly() { # <source> <dest>
  ln -f "$1" "$2" 2>/dev/null && return 0
  ln -sf "$1" "$2" 2>/dev/null && return 0
  cp --reflink=auto -f "$1" "$2" 2>/dev/null && return 0
  cp -c -f "$1" "$2" 2>/dev/null && return 0
  cp -f "$1" "$2"
}
# Materialize an immutable host-store object with zero-copy hardlink or CoW clone when supported,
# falling back to a plain copy across filesystems that support neither.
host_materialize() { # <source> <dest>
  ln -f "$1" "$2" 2>/dev/null && return 0
  cp --reflink=auto -f "$1" "$2" 2>/dev/null && return 0
  cp -c -f "$1" "$2" 2>/dev/null && return 0
  cp -f "$1" "$2"
}
# Write-through a freshly uploaded archive into CMUX_HOST_OBJECT_CACHE so later jobs on this host
# hit local SSD without downloading back from R2. Best-effort: never fails save().
host_put() { # <relative object path> <source archive>
  local path part lock
  [[ -n "${CMUX_HOST_OBJECT_CACHE:-}" && -d "$CMUX_HOST_OBJECT_CACHE" && -w "$CMUX_HOST_OBJECT_CACHE" ]] \
    && [[ -s "$2" ]] && command -v flock >/dev/null 2>&1 || return 0
  path="$(host_object_path "$1")" || return 0
  mkdir -p "$(dirname "$path")" 2>/dev/null || return 0
  if [[ -s "$path" ]]; then
    touch -c "$path" 2>/dev/null || true
    return 0
  fi
  exec {lock}>"$path.lock" 2>/dev/null || return 0  # bash32-parse: ok (the Linux runner pool's host store)
  if flock -w 5 "$lock"; then
    if [[ ! -s "$path" ]]; then
      part="$path.part.$$"
      if host_materialize "$2" "$part" && [[ -s "$part" ]] && mv -f "$part" "$path"; then
        echo "r2-cache: host store seeded ${1##*/} ($(wc -c <"$path" | tr -d ' ') bytes)"
      else
        rm -f "$part"
      fi
    fi
  fi
  exec {lock}>&-  # bash32-parse: ok (the Linux runner pool's host store)
  host_prune
  return 0
}
# Keeps the store under CMUX_HOST_OBJECT_CACHE_MAX_GIB (default 100), least recently used first. One pruner at a
# time; a busy lock skips (the next restore prunes). A file another job is copying stays readable after unlink.
host_prune() {
  local max_kib=$(( ${CMUX_HOST_OBJECT_CACHE_MAX_GIB:-100} * 1048576 )) used plock
  [[ "$max_kib" -gt 0 ]] || return 0
  used="$(du -sk "$CMUX_HOST_OBJECT_CACHE" 2>/dev/null | cut -f1)" || return 0
  [[ "${used:-0}" -gt "$max_kib" ]] || return 0
  exec {plock}>"${CMUX_HOST_OBJECT_CACHE%/}/.prune.lock" 2>/dev/null || return 0  # bash32-parse: ok (the Linux runner pool's host store)
  if flock -n "$plock"; then
    local size f
    while IFS=' ' read -r _ size f; do
      [[ "$used" -le "$max_kib" ]] && break
      rm -f "$f" && used=$(( used - size / 1024 ))
    done < <(find "$CMUX_HOST_OBJECT_CACHE" -type f -path '*/objects/*' ! -name '*.lock' ! -name '*.part.*' \
               -printf '%T@ %s %p\n' 2>/dev/null | sort -n)
  fi
  exec {plock}>&-  # bash32-parse: ok (the Linux runner pool's host store)
  return 0
}
host_drop() { # <relative object path>: an archive that would not unpack is never served again
  [[ -n "${CMUX_HOST_OBJECT_CACHE:-}" ]] || return 0
  local path
  path="$(host_object_path "$1")" && rm -f "$path"
  return 0
}

# rename(2) and nothing else. Where the kernel cannot rename a directory in place (one in an image's lower
# overlayfs layer, such as a one-job runner container's /opt/cargo, answers EXDEV), mv copies the tree and then
# deletes the source where it stands: the "swap" becomes a minutes-long delete under the live path that outlives
# the step's timeout. cmux-tui headless debug job 153199264209: the /opt/cargo/registry restore timed out and
# ~40 s into the next step's cargo build, files cargo was unpacking under registry/src vanished ("failed to
# unpack zerocopy-derive-0.8.62/.cargo_vcs_info.json ... No such file or directory").
rename_dir() { # <from> <to>; fails, changing nothing, where rename(2) fails
  python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$1" "$2" 2>/dev/null
}

# A restore's own staging names are never cache content. Before rename_dir, `mv` put the staging directory INTO a
# directory that had come back meanwhile; the next save packed it, and every restore and save since carried it on
# (2026-12-25: one 7 GiB registry.r2-restoring.30onaS from 12-09 in the Cargo registries of four hosts). Left out of
# both unpack and save, so an archive that has one is clean from its next save.
not_staging='*.r2-restoring.*'

unpack() { # <extension> <archive> <into>
  if [[ "$1" == "tar.zst" ]]; then
    # Consume padding through EOF, otherwise bsdtar exits early and zstd
    # receives SIGPIPE, turning a valid restore into a miss under pipefail.
    zstd -dc "$2" | {
      local tar_status=0
      tar -xf - --exclude="$not_staging" -C "$3" || tar_status=$?
      cat > /dev/null
      return "$tar_status"
    }
  elif command -v pigz >/dev/null 2>&1; then
    pigz -dc "$2" | tar -xf - --exclude="$not_staging" -C "$3"
  else
    tar -xzf "$2" --exclude="$not_staging" -C "$3"
  fi
}

# Shared per-host cargo registries (clippy-base-seed, ios-link-ffi) are read concurrently by sibling elastic slots,
# so a restore must never rename away or delete the live directory: serialize under a lock, skip if already present,
# and merge missing files atomically via hardlink/non-clobbering copy without touching existing files or mtimes.
is_shared_registry_dir() {
  if [[ "${CI_CACHE_R2_MERGE_RESTORE:-}" == "1" ]]; then return 0; fi
  case "${dir%/}" in
    */cmux-clippy-seed-cargo-home/registry|*/cmux-ios-ffi-cargo-home/registry) return 0 ;;
  esac
  return 1
}

merge_tree_non_clobber() { # <from> <to>: atomically add missing files without overwriting or bumping existing mtimes
  python3 -I - "$1" "$2" <<'PY_MERGE'
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import errno
import os
import shutil
import sys
import tempfile

src_root, dst_root = sys.argv[1], sys.argv[2]
os.makedirs(dst_root, exist_ok=True)


def _merge_entry(entry: os.DirEntry, dst_dir: str) -> None:
    src = entry.path
    dst = os.path.join(dst_dir, entry.name)
    if entry.is_symlink():
        try:
            os.symlink(os.readlink(src), dst)
        except FileExistsError:
            pass
        return
    try:
        os.link(src, dst)
    except FileExistsError:
        pass
    except OSError as exc:
        if exc.errno not in (errno.EXDEV, errno.EPERM, errno.EMLINK):
            raise
        fd, tmp = tempfile.mkstemp(prefix=".r2-merge.", dir=dst_dir)
        os.close(fd)
        try:
            shutil.copy2(src, tmp)
            try:
                os.link(tmp, dst)
            except FileExistsError:
                pass
        finally:
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass


def _merge_subtree(pair: tuple[str, str]) -> None:
    stack = [pair]
    while stack:
        cur_src, cur_dst = stack.pop()
        os.makedirs(cur_dst, exist_ok=True)
        with os.scandir(cur_src) as it:
            for entry in it:
                if entry.is_dir(follow_symlinks=False):
                    stack.append((entry.path, os.path.join(cur_dst, entry.name)))
                else:
                    _merge_entry(entry, cur_dst)


# Expand up to 2 levels so Cargo registries (src/index.crates.io-*/<crate>) shard cleanly across workers.
frontier: list[tuple[str, str]] = [(src_root, dst_root)]
for _ in range(2):
    next_frontier: list[tuple[str, str]] = []
    for cur_src, cur_dst in frontier:
        os.makedirs(cur_dst, exist_ok=True)
        with os.scandir(cur_src) as it:
            for entry in it:
                if entry.is_dir(follow_symlinks=False):
                    next_frontier.append((entry.path, os.path.join(cur_dst, entry.name)))
                else:
                    _merge_entry(entry, cur_dst)
    frontier = next_frontier
    if len(frontier) >= 8:
        break

if len(frontier) <= 1:
    for item in frontier:
        _merge_subtree(item)
else:
    workers = min(len(frontier), 8, max(2, os.cpu_count() or 4))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for _ in pool.map(_merge_subtree, frontier):
            pass
PY_MERGE
}

restore_key_merge() { # <key>; non-destructive locked merge restore into shared $dir
  local candidate="$1" parent stamp lock_file work extension staging
  parent="$(dirname "${dir%/}")"
  mkdir -p "$parent" "$dir"
  stamp="$parent/.cmux-registry-restored"
  lock_file="$parent/.cmux-registry-restore.lock"

  _do_merge_restore() {
    if [[ -f "$stamp" ]] && [[ "$(head -c 512 "$stamp" 2>/dev/null | tr -d '[:space:]')" == "$candidate" ]]         && [[ -n "$(find "$dir" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
      echo "r2-cache: shared registry already holds $candidate; skipped"
      return 0
    fi
    work="$(mktemp -d)"
    for extension in tar.zst tar.gz; do
      if [[ "$extension" == "tar.zst" ]] && ! command -v zstd >/dev/null 2>&1; then
        continue
      fi
      if fetch "$namespace/objects/$candidate.$extension" "$work/archive" 2>/dev/null; then
        staging="$(mktemp -d "${dir%/}.r2-merge.XXXXXX")"
        if unpack "$extension" "$work/archive" "$staging"; then
          if ! step_alive; then
            rm -rf "$staging" "$work"
            echo "r2-cache: step ended before $candidate.$extension unpacked; left $dir as it was" >&2
            return 1
          fi
          if merge_tree_non_clobber "$staging" "$dir"; then
            printf '%s\n' "$candidate" > "$stamp.tmp.$$" && mv -f "$stamp.tmp.$$" "$stamp" || rm -f "$stamp.tmp.$$"
            rm -rf "$staging" "$work"
            return 0
          fi
        else
          host_drop "$namespace/objects/$candidate.$extension"
          echo "r2-cache: could not unpack $candidate.$extension"
        fi
        rm -rf "$staging"
      fi
    done
    rm -rf "$work"
    return 1
  }

  if command -v flock >/dev/null 2>&1; then
    (
      flock -x -w 180 9 || { echo "r2-cache: timed out waiting for shared registry lock $lock_file" >&2; exit 1; }
      _do_merge_restore
    ) 9>"$lock_file"
    return $?
  fi
  local lock_dir="$lock_file.d" waited=0
  while ! mkdir "$lock_dir" 2>/dev/null; do
    if (( waited >= 180 )); then
      echo "r2-cache: timed out waiting for shared registry lock $lock_dir" >&2
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  local rc=0
  _do_merge_restore || rc=$?
  rmdir "$lock_dir" 2>/dev/null || true
  return "$rc"
}

restore_key() { # <key>; returns 0 when the directory was restored
  local candidate="$1" work extension target
  if is_shared_registry_dir; then
    restore_key_merge "$candidate"
    return $?
  fi
  # nightly_build_state.py links workspace cache paths to a persistent runner
  # directory. Preserve that link and its populated contents: replacing it
  # would silently move a multi-GiB cache back into the ephemeral workspace.
  if [[ -L "$dir" ]]; then
    target="$(python3 - "$dir" <<'PY2'
import os
import sys
print(os.path.realpath(sys.argv[1]))
PY2
)"
    if [[ -n "$(find "$target" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
      echo "r2-cache: preserving populated symlink target $target"
      return 1
    fi
    dir="$target"
  fi
  # A directory that cannot be renamed in place is never replaced: say so before downloading anything.
  if [[ -e "$dir" ]]; then
    local probe="${dir%/}.r2-restoring.probe.$$"
    if ! rename_dir "$dir" "$probe"; then
      echo "r2-cache: $dir cannot be renamed in place (an image layer?); left as it was"
      return 1
    fi
    rename_dir "$probe" "$dir" || { echo "r2-cache: could not rename $probe back to $dir" >&2; return 1; }
  fi
  work="$(mktemp -d)"
  for extension in tar.zst tar.gz; do
    if [[ "$extension" == "tar.zst" ]] && ! command -v zstd >/dev/null 2>&1; then
      continue
    fi
    if fetch "$namespace/objects/$candidate.$extension" "$work/archive" 2>/dev/null; then
      # Unpack beside the directory and rename it into place only once whole. A step killed mid-unpack
      # (timeout-minutes on a slow runner) never reaches any cleanup here, and half a cargo target left in
      # place failed the build on missing .rmeta files (machine channel run 46003645716, aarch64 leg); now
      # such a kill leaves the directory as it was and only the staging directory behind.
      local staging stale
      mkdir -p "$(dirname "$dir")"
      # An earlier killed restore's staging directory: a persistent runner workspace would keep it for good. Only one
      # over an hour old: a younger one may be another step's, unpacking right now (base linux job 160359119949,
      # 2026-12-26 00:20Z: two steps deleted each other's and both ended in "could not unpack").
      for stale in "${dir%/}".r2-restoring.*; do
        [[ -d "$stale" && -n "$(find "$stale" -maxdepth 0 -mmin +60)" ]] && rm -rf "$stale"
      done
      staging="$(mktemp -d "${dir%/}.r2-restoring.XXXXXX")"
      if unpack "$extension" "$work/archive" "$staging"; then
        if ! step_alive; then
          # Orphaned by a step timeout: the job has moved on and may be writing in $dir now.
          rm -rf "$staging" "$work"
          echo "r2-cache: step ended before $candidate.$extension unpacked; left $dir as it was" >&2
          return 1
        fi
        # Rename the old directory aside before the new one goes in, so a delete that outlives this step
        # only ever removes the set-aside copy, never the directory a later step builds in.
        local aside="${dir%/}.r2-restoring.old.$$"
        if [[ -e "$dir" ]] && ! rename_dir "$dir" "$aside"; then
          rm -rf "$staging" "$work"
          echo "r2-cache: $dir cannot be renamed in place; left it as it was"
          return 1
        fi
        if ! rename_dir "$staging" "$dir"; then
          if [[ -e "$aside" ]]; then rename_dir "$aside" "$dir" || true; fi
          rm -rf "$staging" "$work"
          echo "r2-cache: could not rename $candidate.$extension into $dir; left it as it was"
          return 1
        fi
        rm -rf "$aside" "$work"
        return 0
      fi
      # A truncated or corrupt archive must not leave half a cache behind.
      rm -rf "$staging"
      host_drop "$namespace/objects/$candidate.$extension"
      echo "r2-cache: could not unpack $candidate.$extension"
    fi
  done
  rm -rf "$work"
  return 1
}

restore() {
  set_output cache-hit false
  if [[ -z "${CI_CACHE_R2_PUBLIC_URL:-}" ]]; then
    echo "r2-cache: CI_CACHE_R2_PUBLIC_URL is not set; treating as a miss"
    return 0
  fi
  local fetch_budget="${CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS:-}"
  if [[ -n "$fetch_budget" ]]; then
    if [[ ! "$fetch_budget" =~ ^[1-9][0-9]{0,4}$ ]]; then
      echo "r2-cache: invalid CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS; treating as a miss"
      return 0
    fi
    restore_fetch_deadline=$((SECONDS + fetch_budget))
  fi
  local r2_prism="$script_dir/r2_cache_prism_cache.py"
  if [[ "${CI_CACHE_R2_MERGE:-0}" != "1" ]] && [[ -f "$r2_prism" ]] && command -v python3 >/dev/null 2>&1; then
    if python3 -I "$r2_prism" restore --namespace "$platform" --key "$key" --dest "$dir" --parent-pid "$started_under" >/dev/null 2>&1; then
      echo "r2-cache: restored $key (prism-cas)"
      set_output cache-hit true
      set_output cache-matched-key "$key"
      return 0
    fi
  fi
  if restore_key "$key"; then
    if [[ "${CI_CACHE_R2_MERGE:-0}" != "1" ]] && [[ -f "$r2_prism" ]] && command -v python3 >/dev/null 2>&1; then
      python3 -I "$r2_prism" store --namespace "$platform" --key "$key" --src "$dir" >/dev/null 2>&1 || true
    fi
    echo "r2-cache: restored $key"
    set_output cache-hit true
    set_output cache-matched-key "$key"
    return 0
  fi
  local prefix pointer matched
  for prefix in "$@"; do
    [[ -n "$prefix" ]] || continue
    valid_name "$prefix" || { echo "r2-cache: skipping invalid prefix $prefix"; continue; }
    pointer="$(mktemp)"
    if fetch "$namespace/latest/$prefix" "$pointer" 2>/dev/null; then
      matched="$(head -c 512 "$pointer" | tr -d '[:space:]')"
      rm -f "$pointer"
      if valid_name "$matched" && [[ "$matched" == "$prefix"* ]] && restore_key "$matched"; then
        echo "r2-cache: restored $matched for prefix $prefix"
        set_output cache-matched-key "$matched"
        return 0
      fi
    else
      rm -f "$pointer"
    fi
  done
  if (( restore_fetch_deadline > 0 && SECONDS >= restore_fetch_deadline )); then
    echo "r2-cache: restore fetch budget of ${fetch_budget}s exhausted; treating as a miss"
  else
    echo "r2-cache: no entry for $key"
  fi
}

# Authenticated S3 metadata reads avoid CDN state when publishing pointers.
request() {
  printf 'user = "%s:%s"\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" \
    | curl --config - --silent --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 1800 \
        --aws-sigv4 "aws:amz:auto:s3" \
        -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" \
        -o /dev/null -w '%{http_code}' "$@"
}

header() {
  awk -v name="$1:" 'tolower($1) == name {gsub("\r", ""); value=$2} END {print value}' "$2"
}

valid_generation() { [[ "$1" =~ ^[0-9]{1,12}$ ]]; }

# request with the response body written to <file> instead of discarded.
request_to() { # <body file> <curl args...>
  local out="$1"
  shift
  printf 'user = "%s:%s"\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" \
    | curl --config - --silent --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 1800 \
        --aws-sigv4 "aws:amz:auto:s3" \
        -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" \
        -o "$out" -w '%{http_code}' "$@"
}

# One PUT takes at most 5 GiB (R2 answers a larger one HTTP 400, EntityTooLarge): the machine channel's
# cargo workspace delta with rustc's incremental state packed 15 GB into a 5140 MiB archive, and both
# legs of seed run 45982767555 (2026-11-27) published nothing. An archive above this many bytes goes up
# as a multipart upload instead; the object, its key and every restore stay the same. Parts go up
# CI_CACHE_R2_PART_JOBS at a time: one stream moved the 5853 MB delta in 3 min 18 s (machine channel run
# 45998862249, x86_64, 2026-11-27), all of it before the channel could point at the new build.
# One PUT is one stream: the cmux-tui darwin leg's 1942 MB workspace delta took 115-235 s as a single PUT
# (~9 MB/s from one Linux host's runners, 2026-12-03), on the nightly's critical path because publish waits
# on the whole build job. Anything above 256 MiB now goes up in 128 MiB parts, six at a time.
multipart_bytes="${CI_CACHE_R2_MULTIPART_BYTES:-268435456}"
part_bytes="${CI_CACHE_R2_PART_BYTES:-134217728}"
part_jobs="${CI_CACHE_R2_PART_JOBS:-6}"
[[ "$multipart_bytes" =~ ^[0-9]+$ ]] || multipart_bytes=268435456
[[ "$part_bytes" =~ ^[0-9]+$ ]] && ((part_bytes >= 5242880)) || part_bytes=134217728
[[ "$part_jobs" =~ ^[0-9]+$ ]] && ((part_jobs >= 1)) || part_jobs=6

# Uploads one part and writes "<status> <etag>" to <work>/part.<n>.result.
upload_part() { # <archive> <url> <query> <work> <part number> <offset> <archive size>
  local archive="$1" url="$2" query="$3" work="$4" n="$5" offset="$6" size="$7" status attempt length
  length=$((size - offset))
  if (( length > part_bytes )); then length=$part_bytes; fi
  # Seek directly and require the expected bytes. tail | head can exit with
  # SIGPIPE under pipefail and a short read can silently upload a partial part.
  if ! python3 - "$archive" "$work/part.$n" "$offset" "$length" <<'PY'
import sys
source, dest, offset, length = sys.argv[1:]
remaining = int(length)
if remaining <= 0:
    raise SystemExit("invalid multipart range")
with open(source, "rb") as inp, open(dest, "wb") as out:
    inp.seek(int(offset))
    while remaining:
        chunk = inp.read(min(remaining, 1024 * 1024))
        if not chunk:
            raise SystemExit("short multipart archive read")
        out.write(chunk)
        remaining -= len(chunk)
PY
  then
    echo "r2-cache: failed to extract part $n" >&2
    rm -f "$work/part.$n"
    printf '000\n' > "$work/part.$n.result"
    return 0
  fi
  for attempt in 1 2 3; do
    status="$(request --dump-header "$work/part.$n.headers" -T "$work/part.$n" \
      "$url?partNumber=$n&$query")" || status=000
    [[ "$status" == 000 || "$status" == 5?? ]] && ((attempt < 3)) || break
    echo "r2-cache: part $n attempt $attempt got HTTP $status; retrying" >&2
    sleep "$((attempt * 5))"
  done
  rm -f "$work/part.$n"
  local etag=""
  if [[ "$status" == 200 && -s "$work/part.$n.headers" ]]; then
    etag="$(header etag "$work/part.$n.headers")"
  fi
  printf '%s %s\n' "$status" "$etag" > "$work/part.$n.result"
}

# Prints the HTTP status: 200 once the object exists, anything else when it does not. No If-None-Match
# on the completion (R2 does not document it there); the caller reads the stored generation back from a
# HEAD, as after a lost conditional PUT, so a concurrent writer of the same key is handled the same way.
multipart_upload() { # <archive> <url> <generation> <work dir>
  local archive="$1" url="$2" generation="$3" work="$4" size upload_id status number=1 offset=0 etag
  size="$(wc -c < "$archive" | tr -d ' ')"
  status="$(request_to "$work/create.xml" -X POST -H "x-amz-meta-generation: $generation" \
    -H 'content-type: application/octet-stream' --data-binary '' "$url?uploads=")" || status=000
  upload_id="$(sed -n 's:.*<UploadId>\([^<]*\)</UploadId>.*:\1:p' "$work/create.xml" 2>/dev/null | head -1)"
  if [[ "$status" != 200 || -z "$upload_id" ]]; then
    echo "r2-cache: multipart create got HTTP $status" >&2
    echo "$status"
    return 0
  fi
  # The id is opaque and may hold base64's + / =, which a query string must escape.
  local query
  query="uploadId=$(printf '%s' "$upload_id" | sed -e 's/%/%25/g' -e 's/+/%2B/g' -e 's:/:%2F:g' -e 's/=/%3D/g')"
  local parts=$(((size + part_bytes - 1) / part_bytes)) result first finished
  printf '<CompleteMultipartUpload>' > "$work/complete.xml"
  # Wait for every worker in a batch before checking its result, so no worker
  # races the abort. Never schedule another batch after an exhausted failure.
  # Plain wait also works with the system Bash on macOS.
  while ((number <= parts)); do
    first=$number
    for ((offset = 0; offset < part_jobs && number <= parts; offset++, number++)); do
      upload_part "$archive" "$url" "$query" "$work" "$number" "$(((number - 1) * part_bytes))" "$size" &
    done
    wait
    for ((finished = first; finished < number; finished++)); do
      result="$(cat "$work/part.$finished.result" 2>/dev/null || echo 000)"
      status="${result%% *}" etag="${result#* }"
      [[ "$result" == *' '* ]] || etag=""
      if [[ "$status" != 200 || -z "$etag" ]]; then
        echo "r2-cache: part $finished got HTTP $status (etag=${etag:+present}); aborting before later batches" >&2
        request -X DELETE "$url?$query" >/dev/null 2>&1 || true
        # HTTP 200 without an ETag is an incomplete receipt, not a saved object.
        [[ "$status" != 200 ]] || status=000
        echo "$status"
        return 0
      fi
      printf '<Part><PartNumber>%d</PartNumber><ETag>%s</ETag></Part>' "$finished" "$etag" >> "$work/complete.xml"
    done
  done
  printf '</CompleteMultipartUpload>' >> "$work/complete.xml"
  status="$(request_to "$work/completed.xml" -X POST -H 'content-type: application/xml' \
    --data-binary "@$work/complete.xml" "$url?$query")" || status=000
  # S3 can answer a failed completion with 200 and an <Error> body.
  if [[ "$status" == 200 ]] && grep -q '<Error>' "$work/completed.xml" 2>/dev/null; then status=500; fi
  if [[ "$status" != 200 ]]; then
    echo "r2-cache: multipart complete got HTTP $status; aborting the upload" >&2
    request -X DELETE "$url?$query" >/dev/null 2>&1 || true
    echo "$status"
    return 0
  fi
  echo "r2-cache: uploaded $parts parts, $part_jobs at a time" >&2
  echo 200
}

publish_pointer() { # <prefix> <work dir> <archive generation>
  local prefix="$1" work="$2" generation="$3" attempt status etag current condition
  local url="${CI_CACHE_R2_ENDPOINT%/}/$CI_CACHE_R2_BUCKET/$namespace/latest/$prefix"
  for attempt in 1 2 3 4; do
    status="$(request --head --dump-header "$work/headers" "$url")" || return 1
    if [[ "$status" == 200 ]]; then
      current="$(header x-amz-meta-generation "$work/headers")"
      current="${current:-0}"
      valid_generation "$current" || return 1
      # Keep the archive's original generation when retrying a previously
      # uploaded key, so a late retry cannot promote an old archive.
      if (( 10#$current > 10#$generation )); then
        echo "r2-cache: pointer $prefix names a newer save (generation $current > $generation); left as is"
        return 0
      fi
      # The same run already published it: done only if the pointer names this key. A second key that
      # run saves under the prefix (another leg, a later step) still moves the pointer to itself.
      if (( 10#$current == 10#$generation )); then
        [[ "$(request_to "$work/current" "$url")" == 200 ]] || return 1
        [[ "$(head -c 512 "$work/current" | tr -d '[:space:]')" == "$(tr -d '[:space:]' < "$work/pointer")" ]] && return 0
      fi
      etag="$(header etag "$work/headers")"
      [[ -n "$etag" ]] || return 1
      condition="If-Match: $etag"
    elif [[ "$status" == 404 ]]; then
      condition='If-None-Match: *'
    else
      return 1
    fi
    status="$(request -H "$condition" -H "x-amz-meta-generation: $generation" \
      -H "content-type: text/plain" -H "cache-control: no-store" \
      -T "$work/pointer" "$url")" || return 1
    [[ "$status" == 200 ]] && return 0
    # A concurrent writer won. Re-read its generation before trying again.
    [[ "$status" == 412 || "$status" == 409 ]] || return 1
  done
  return 1
}

# A save that writes nothing: a warning, or with CACHE_REQUIRED=true an error that fails the step.
# A writer whose entry pull requests compare against (the base's test log) is required: from #57363
# (02:53Z) to #57975 (2026-11-26 15:35Z) its save had no credentials, warned "nothing saved" and went
# green, so every red acpmux pull request found no base log and had each base red charged to it.
not_saved() {
  if [[ "${CACHE_REQUIRED:-}" == true ]]; then
    echo "::error::r2-cache: $1 (a required save)"
    return 1
  fi
  echo "::warning::r2-cache: $1"
  return 0
}

# The archive is written whole before its upload (an S3 PUT needs its length). Its size is at most the
# directory's, so a save whose disk lacks that room plus headroom is skipped with a warning: the cache
# misses once, and the job stays green. Filling the disk instead killed the runner itself: machine
# channel x86_64 musl leg, job 140250090793 (2026-11-27, cmux-runner-pool-e5a-0207), "No space left on
# device" in the runner's own _diag log while "Save the workspace delta to R2" wrote its archive.
room_for_archive() { # <work dir>
  local need_kib free_kib headroom_kib="${CI_CACHE_R2_SAVE_HEADROOM_KIB:-1048576}"
  [[ "$headroom_kib" =~ ^[0-9]+$ ]] || headroom_kib=1048576
  need_kib="$(du -sk "$dir" 2>/dev/null | cut -f1)" || need_kib=""
  free_kib="$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }')" || free_kib=""
  [[ "$need_kib" =~ ^[0-9]+$ && "$free_kib" =~ ^[0-9]+$ ]] || return 0
  if ((free_kib < need_kib + headroom_kib)); then
    room_short="$key not saved: $((free_kib >> 10)) MiB free for its archive, $(((need_kib + headroom_kib) >> 10)) MiB needed (scripts/ci/r2-cache.sh room_for_archive)"
    return 1
  fi
  echo "r2-cache: $((free_kib >> 10)) MiB free, archive at most $((need_kib >> 10)) MiB"
}

save() {
  local name
  for name in CI_CACHE_R2_ENDPOINT CI_CACHE_R2_BUCKET CI_CACHE_R2_PUBLIC_URL AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
    if [[ -z "${!name:-}" ]]; then
      not_saved "$name is not set; nothing saved"
      return
    fi
  done
  if [[ ! -d "$dir" ]]; then
    not_saved "$dir does not exist; nothing saved"
    return
  fi

  local extension="tar.gz" work status generation url uploaded_here=0
  command -v zstd >/dev/null 2>&1 && extension="tar.zst"
  # GITHUB_RUN_ID increases across every workflow in the repository, in the
  # order runs were created. Run numbers count per workflow, and nightly.yml
  # and seed-derived-data.yml write the same prefixes.
  generation="${GITHUB_RUN_ID:-0}"
  valid_generation "$generation" || { not_saved "invalid run ID; nothing saved"; return; }
  work="$(mktemp -d)"
  url="${CI_CACHE_R2_ENDPOINT%/}/$CI_CACHE_R2_BUCKET/$namespace/objects/$key.$extension"
  status="$(request --head --dump-header "$work/headers" "$url")" || status=000
  # CI_CACHE_R2_SKIP_SUPERSEDED=1: a newer run already saved under this key's deepest prefix, so every
  # pointer would be "left as is" and the archive would never be restored by prefix. Skip archiving and
  # uploading it (the cmux-tui workspace delta: minutes on the publish path for an orphan object).
  if [[ "$status" == 404 && "${CI_CACHE_R2_SKIP_SUPERSEDED:-}" == 1 && "$key" == *-* ]]; then
    local newest
    if [[ "$(request --head --dump-header "$work/latest" \
      "${CI_CACHE_R2_ENDPOINT%/}/$CI_CACHE_R2_BUCKET/$namespace/latest/${key%-*}-")" == 200 ]]; then
      newest="$(header x-amz-meta-generation "$work/latest")"
      if valid_generation "${newest:-0}" && (( 10#${newest:-0} > 10#$generation )); then
        rm -rf "$work"
        echo "r2-cache: ${key%-*}- already names a newer save (generation $newest > $generation); nothing to save"
        return 0
      fi
    fi
  fi
  local room_short=""
  if [[ "$status" == 404 ]] && ! room_for_archive "$work"; then
    rm -rf "$work"
    not_saved "$room_short"
    return
  fi
  if [[ "$status" == 404 ]]; then
    if [[ "$extension" == "tar.zst" ]]; then
      tar -cf - --exclude="$not_staging" -C "$dir" . | zstd -T0 -3 -q -o "$work/archive"
    elif command -v pigz >/dev/null 2>&1; then
      tar -cf - --exclude="$not_staging" -C "$dir" . | pigz -1 > "$work/archive"
    else
      tar -cf - --exclude="$not_staging" -C "$dir" . | gzip -1 > "$work/archive"
    fi
    echo "r2-cache: archive is $(du -m "$work/archive" | cut -f1) MB"
    # A dropped connection (HTTP 000: no response, which curl's own --retry does not retry) or a 5xx
    # sends the archive again, up to 3 times: the fat cargo legs' first 1483 MB save got 000 and
    # published nothing (job 140187794318, 2026-11-26). An upload the bucket kept before the drop
    # answers the retry with 412, read back below like a concurrent writer's.
    local attempt
    if (($(wc -c < "$work/archive" | tr -d ' ') > multipart_bytes)); then
      status="$(multipart_upload "$work/archive" "$url" "$generation" "$work")"
      # Read the stored generation back, as after a 412: another writer may have completed first.
      if [[ "$status" == 200 ]]; then
        uploaded_here=1
        status=412
      fi
    else
      for attempt in 1 2 3; do
        status="$(request -H 'If-None-Match: *' -H "x-amz-meta-generation: $generation" \
          -H 'content-type: application/octet-stream' -T "$work/archive" "$url")" || status=000
        [[ "$status" == 000 || "$status" == 5?? ]] && ((attempt < 3)) || break
        echo "r2-cache: archive upload attempt $attempt got HTTP $status; retrying"
        sleep "$((attempt * 5))"
      done
    fi
    if [[ "$status" == 412 ]]; then
      status="$(request --head --dump-header "$work/headers" "$url")" || status=000
    elif [[ "$status" == 200 ]]; then
      uploaded_here=1
      # The archive was created by this run; no metadata read is needed.
      printf 'x-amz-meta-generation: %s\n' "$generation" > "$work/headers"
    fi
  elif [[ "$status" == 200 ]]; then
    echo "r2-cache: $key already exists; not saving archive, checking pointers"
  fi
  if [[ "$status" != 200 ]]; then
    rm -rf "$work"
    not_saved "archive request failed (HTTP $status); nothing published"
    return
  fi
  generation="$(header x-amz-meta-generation "$work/headers")"
  generation="${generation:-0}"
  if ! valid_generation "$generation"; then
    rm -rf "$work"
    not_saved "invalid stored generation; nothing published"
    return
  fi

  # One pointer per dash-terminated prefix, so any restore prefix finds the
  # newest key. Pointers go last: a reader never sees one without its object.
  # Publish all prefixes concurrently (each in its own temp subdir) and overlap
  # local host_put write-through with the pointer HTTPS round-trips.
  local r2_prism="$script_dir/r2_cache_prism_cache.py"
  local host_put_pid=""
  if [[ "${uploaded_here:-0}" == 1 && -s "$work/archive" ]]; then
    host_put "$namespace/objects/$key.$extension" "$work/archive" &
    host_put_pid=$!
    if [[ -f "$r2_prism" ]] && command -v python3 >/dev/null 2>&1; then
      python3 -I "$r2_prism" store --namespace "$platform" --key "$key" --src "$dir" >/dev/null 2>&1 || true
    fi
  fi
  local prefix="" part rest="$key" missed=""
  local -a prefixes=() ptr_pids=()
  local idx=0 ptr_dir
  printf '%s\n' "$key" > "$work/pointer"
  while [[ "$rest" == *-* ]]; do
    part="${rest%%-*}"
    rest="${rest#*-}"
    prefix="$prefix$part-"
    prefixes+=("$prefix")
  done
  if (( ${#prefixes[@]} <= 1 )); then
    for prefix in ${prefixes[@]+"${prefixes[@]}"}; do
      publish_pointer "$prefix" "$work" "$generation" || missed="$missed $prefix"
    done
  else
    for ((idx = 0; idx < ${#prefixes[@]}; idx++)); do
      ptr_dir="$work/ptr-$idx"
      mkdir -p "$ptr_dir"
      cp "$work/pointer" "$ptr_dir/pointer"
      publish_pointer "${prefixes[$idx]}" "$ptr_dir" "$generation" &
      ptr_pids+=("$!")
    done
    for ((idx = 0; idx < ${#prefixes[@]}; idx++)); do
      wait "${ptr_pids[$idx]}" || missed="$missed ${prefixes[$idx]}"
    done
  fi
  if [[ -n "$host_put_pid" ]]; then
    wait "$host_put_pid" || true
  fi
  rm -rf "$work"
  # A reader restores by prefix through these pointers: one left behind hides this save from it.
  [[ -z "$missed" ]] || { not_saved "pointer(s)$missed not updated"; return; }
  echo "r2-cache: saved $key"
}

if [[ "$mode" == "restore" ]]; then
  restore "$@" || { echo "r2-cache: restore failed; treating as a miss"; set_output cache-hit false; }
else
  save
fi
