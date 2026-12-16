#!/usr/bin/env bash
# Resolve a stable Cargo target directory for a managed fleet build.
#
# This helper is intentionally credential-free. HQ injects sccache and the
# worker-only R2 configuration in the managed worker recipe. Source checkouts
# use this file only to derive a target path from the toolchain selected by the
# manifest and the requested target triple.
#
# Source this file, then call:
#   fleet_rust_target_dir PROJECT [TARGET_TRIPLE] [MANIFEST_DIR]
#
# PROJECT is a short workspace name (for example acpmux, chief, or cmux-tui).
# MANIFEST_DIR is the directory Cargo/rustup should inspect for its manifest;
# it defaults to the caller's current directory.

fleet_rust_cache_slug() {
  local value="${1:-}"
  [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 2
  value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
  printf '%s\n' "$value"
}

fleet_rust_target_dir() {
  local project="${1:-}"
  local requested_target="${2:-}"
  local manifest_dir="${3:-$PWD}"
  local toolchain rust_release rust_host target root project_key toolchain_key target_key

  project_key="$(fleet_rust_cache_slug "$project")" || {
    echo "fleet-rust-cache: invalid project name" >&2
    return 2
  }
  [[ -d "$manifest_dir" ]] || {
    echo "fleet-rust-cache: manifest directory does not exist: $manifest_dir" >&2
    return 2
  }

  # Resolve both values from the manifest's working directory. `rustc` and
  # `rustup` proxies honor rust-toolchain.toml only after changing into it.
  toolchain="$(cd "$manifest_dir" && rustup show active-toolchain 2>/dev/null | awk 'NR == 1 {print $1}')" || true
  rust_release="$(cd "$manifest_dir" && rustc -Vv 2>/dev/null | awk -F': ' '$1 == "release" {print $2; exit}')" || true
  rust_host="$(cd "$manifest_dir" && rustc -Vv 2>/dev/null | awk -F': ' '$1 == "host" {print $2; exit}')" || true
  [[ -n "$toolchain" && -n "$rust_release" && -n "$rust_host" ]] || {
    echo "fleet-rust-cache: cannot identify the manifest Rust toolchain in $manifest_dir" >&2
    return 78
  }
  target="${requested_target:-${CARGO_BUILD_TARGET:-$rust_host}}"
  target_key="$(fleet_rust_cache_slug "$target")" || {
    echo "fleet-rust-cache: invalid target triple" >&2
    return 2
  }
  toolchain_key="$(fleet_rust_cache_slug "${toolchain}-${rust_release}-${rust_host}")" || {
    echo "fleet-rust-cache: invalid toolchain identity" >&2
    return 2
  }
  root="${CMUX_FLEET_RUST_TARGET_ROOT:-${CI_SHARED_CACHE_DIR:-$HOME/.cache/cmux-build-fleet}/rust-targets}"
  [[ -n "$root" && "$root" != */.. && "$root" != *$'\n'* ]] || {
    echo "fleet-rust-cache: invalid target root" >&2
    return 2
  }
  root="${root%/}"
  fleet_rust_free_slot "$root/$project_key/$toolchain_key/$target_key"
}

# A host runs several runner slots, and one shared target dir made a sibling's
# build wait out the other's: on 2026-11-29 a reload build sat 17.5 min in
# "Blocking waiting for file lock on artifact directory" behind a build of
# another commit, then rebuilt what that build replaced, and the job hit its
# 60 min timeout. Return the first of CMUX_FLEET_RUST_TARGET_SLOTS dirs (slot 0
# is BASE itself, so an uncontended host keeps today's warm dir) whose Cargo
# locks are free and that no job picked in the last FLEET_RUST_PICK_HOLD_S
# (setup runs between the pick and Cargo taking its lock; a repeat call from the
# same job gets its own slot back). All busy: BASE, and
# Cargo waits as before.
fleet_rust_free_slot() {
  local base="$1" slots="${CMUX_FLEET_RUST_TARGET_SLOTS:-3}" hold="${FLEET_RUST_PICK_HOLD_S:-900}"
  local me="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-${GITHUB_JOB:-$$}"
  [[ "$slots" =~ ^[1-9][0-9]*$ ]] || slots=1
  [[ "$hold" =~ ^[0-9]+$ ]] || hold=900
  if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "$base"
    return 0
  fi
  python3 - "$base" "$slots" "$hold" "$me" "${RUNNER_NAME:-}" <<'PY'
import fcntl
import hashlib
import os
import sys
import tempfile
import time

base, slots, hold, me, runner = sys.argv[1:]
slots, hold = int(slots), int(hold)
# Matrix siblings have the same run/attempt/job but occupy different runners.
if runner:
    me += "-runner-" + hashlib.sha256(runner.encode()).hexdigest()[:16]


def cargo_locked(path, depth=0):
    # Probe the lock directly. At the deepest level there is no reason to
    # enumerate every object/fingerprint file in a large target directory.
    try:
        fd = os.open(os.path.join(path, ".cargo-lock"), os.O_RDONLY)
    except OSError:
        pass
    else:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return True
        finally:
            os.close(fd)
    if depth >= 3:
        return False
    try:
        with os.scandir(path) as entries:
            for entry in entries:
                if entry.is_dir(follow_symlinks=False) and cargo_locked(entry.path, depth + 1):
                    return True
    except OSError:
        pass
    return False


def read_pick(path):
    try:
        with open(os.path.join(path, ".fleet-picked"), encoding="utf-8") as f:
            picked, owner = f.readline().strip().split(maxsplit=1)
        return int(picked), owner
    except (OSError, ValueError):
        return 0, ""


def write_pick(path, now):
    os.makedirs(path, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".fleet-picked.", dir=path)
    try:
        mask = os.umask(0)
        os.umask(mask)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            os.fchmod(f.fileno(), 0o666 & ~mask)
            f.write(f"{now} {me}\n")
        os.replace(tmp, os.path.join(path, ".fleet-picked"))
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def choose():
    now = int(time.time())
    free_but_picked = None
    for i in range(slots):
        path = base if i == 0 else f"{base}-slot{i}"
        if cargo_locked(path):
            continue
        picked, owner = read_pick(path)
        if owner != me and now - picked < hold:
            free_but_picked = free_but_picked or path
            continue
        write_pick(path, now)
        return path
    # Preserve the existing bounded-pool fallback; Cargo still owns build locks.
    return free_but_picked or base


try:
    os.makedirs(os.path.dirname(base) or ".", exist_ok=True)
    # All slots for this base share a short reservation lock, never the build lock.
    fd = os.open(base + ".fleet-pick.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o660)
    try:
        deadline = time.monotonic() + 5
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError("fleet pick lock busy")
                time.sleep(0.01)
        print(choose())
    finally:
        os.close(fd)
except OSError as exc:
    print(f"fleet-rust-cache: reservation unavailable ({exc}); using ordinary Cargo lock", file=sys.stderr)
    # A non-writable/shared filesystem or stalled picker cannot prevent Cargo
    # from running. Fall back to the ordinary Cargo-locked target.
    print(base)
PY
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    --target-dir)
      [[ $# -ge 2 && $# -le 4 ]] || {
        echo "usage: $0 --target-dir PROJECT [TARGET_TRIPLE] [MANIFEST_DIR]" >&2
        exit 2
      }
      fleet_rust_target_dir "$2" "${3:-}" "${4:-$PWD}"
      ;;
    -h|--help)
      sed -n '2,17p' "$0" | sed 's/^# //'
      ;;
    *)
      echo "usage: $0 --target-dir PROJECT [TARGET_TRIPLE] [MANIFEST_DIR]" >&2
      exit 2
      ;;
  esac
fi
