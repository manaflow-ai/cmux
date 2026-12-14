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
  local i dir now picked by me free_but_picked=""
  me="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-${GITHUB_JOB:-$$}"
  [[ "$slots" =~ ^[1-9][0-9]*$ ]] || slots=1
  now="$(date +%s)"
  for ((i = 0; i < slots; i++)); do
    dir="$base"
    ((i == 0)) || dir="$base-slot$i"
    fleet_rust_dir_locked "$dir" && continue
    picked=0 by=""
    [[ -r "$dir/.fleet-picked" ]] && read -r picked by <"$dir/.fleet-picked" || true
    [[ "${picked:-}" =~ ^[0-9]+$ ]] || picked=0
    # A slot this job picked already is its own.
    if [[ "${by:-}" != "$me" ]] && ((now - picked < hold)); then
      [[ -n "$free_but_picked" ]] || free_but_picked="$dir"
      continue
    fi
    mkdir -p "$dir" 2>/dev/null && printf '%s %s\n' "$now" "$me" >"$dir/.fleet-picked" 2>/dev/null
    printf '%s\n' "$dir"
    return 0
  done
  printf '%s\n' "${free_but_picked:-$base}"
}

# True when a Cargo build holds a lock under DIR. Cargo takes flock(2) on each
# profile's .cargo-lock; probe it without blocking.
fleet_rust_dir_locked() {
  local dir="$1"
  [[ -d "$dir" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$dir" <<'PY'
import fcntl, os, sys
root = sys.argv[1]
for top, dirs, files in os.walk(root):
    if top[len(root):].count(os.sep) >= 3:
        dirs[:] = []
    if ".cargo-lock" in files:
        try:
            fd = os.open(os.path.join(top, ".cargo-lock"), os.O_RDONLY)
        except OSError:
            continue
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            sys.exit(0)
        finally:
            os.close(fd)
sys.exit(1)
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
