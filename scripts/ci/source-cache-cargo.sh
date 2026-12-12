#!/usr/bin/env bash
# Read Cargo.lock inputs from the public source CAS before Cargo can reach crates.io.
# The source cache is content addressed, so the lock checksum is the read key. A miss
# falls through to fetch_crates.py's normal verified upstream path and is counted.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

cache="${CARGO_HOME:-$HOME/.cargo}"
source_url="${CMUX_SOURCE_CACHE_URL:-https://ci-cache-next.cmux.com/source-cas/v1}"
registry_dir=""
for candidate in "$cache/registry/src"/index.crates.io-*; do
  [[ -d "$candidate" ]] || continue
  name="${candidate##*/}"
  [[ "$name" =~ ^index\.crates\.io-[0-9a-f]{16}$ ]] || continue
  registry_dir="$name"
  break
done
registry_dir="${registry_dir:-index.crates.io-1949cf8c6b5b557f}"

# A small reducer lane may provide its own validated projection of Cargo.lock.
# An explicit scope must never silently widen to every workspace on a miss.
locks=()
if (( $# > 0 )); then
  if (( $# != 2 )) || [[ "$1" != --lock || ! -f "$2" || ! -s "$2" ]]; then
    echo "usage: source-cache-cargo.sh [--lock NONEMPTY_LOCKFILE]" >&2
    exit 2
  fi
  locks+=("$2")
else
  # Every cmux-tui workspace has its own lockfile, and the top-minute CI jobs all
  # enter through this action. Read each tracked input by its package checksum so a
  # job cannot fall back to crates.io simply because its workspace is nested. The
  # cargo-zigbuild installer is a separate Cargo workspace, so its published lock
  # is an explicit input too.
  while IFS= read -r relative_lock; do
    [[ -f "$root/$relative_lock" ]] || continue
    locks+=("$root/$relative_lock")
  done < <(git -C "$root" ls-files -- 'cmux-tui/Cargo.lock' 'cmux-tui/**/Cargo.lock' \
    'cmux-tui/build-support/notices/cargo-zigbuild-0.20.0.Cargo.lock')
fi
(( ${#locks[@]} > 0 )) || exit 0

args=(python3 "$root/cmux-tui/build-support/notices/fetch_crates.py" --cache "$cache")
for lock in "${locks[@]}"; do
  args+=(--lock "$lock")
done

echo "source cache: reading ${#locks[@]} Cargo.lock input(s) by checksum"
CMUX_SOURCE_CACHE_URL="$source_url" CMUX_CARGO_REGISTRY_DIR="$registry_dir" "${args[@]}"
