#!/usr/bin/env bash
# Read Cargo.lock inputs from the public source CAS before Cargo can reach crates.io.
# The source cache is content addressed, so the lock checksum is the read key. A miss
# falls through to fetch_crates.py's normal verified upstream path and is counted.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
lock_root="$root/cmux-tui"
[[ -f "$lock_root/Cargo.lock" ]] || exit 0

cache="${CARGO_HOME:-$HOME/.cargo}"
source_url="${CMUX_SOURCE_CACHE_URL:-https://ci-cache-next.cmux.com/source-cas/v1}"
locks=("$lock_root/Cargo.lock")
screen_detection_lock="$lock_root/bindings/examples/rust-agent-screen-detection/Cargo.lock"
[[ -f "$screen_detection_lock" ]] && locks+=("$screen_detection_lock")

args=(python3 "$root/cmux-tui/build-support/notices/fetch_crates.py" --cache "$cache")
for lock in "${locks[@]}"; do
  args+=(--lock "$lock")
done

echo "source cache: reading ${#locks[@]} Cargo.lock input(s) by checksum"
CMUX_SOURCE_CACHE_URL="$source_url" "${args[@]}"
