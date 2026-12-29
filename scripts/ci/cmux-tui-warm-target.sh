#!/usr/bin/env bash
# Print the Cargo target directory cmux-tui's macOS job builds into.
# Usage: scripts/ci/cmux-tui-warm-target.sh  (from any directory; prints one path)
#
# On an owned Mac (a `-glaeda` runner) the target is kept between jobs, per runner and
# workspace, so a dispatch rebuilds only the crates its commit changed. The Actions cache
# never warms this job there: only feat-cmux-next may save from an owned mini, and nothing
# dispatches cmux-tui.yml on feat-cmux-next, so the repository held no cmux-tui-macos entry
# and every macOS job compiled the workspace cold (2026-11-08: clippy 3.6 min, then the
# focused filter's test build 10.6 min of a 30 min job; 1 of 72 dispatches since 11-07
# passed, several on the 40 min timeout).
#
# Anywhere else it prints cmux-tui/target, the job's old cold target.
#
# The tree lives under ~/Library/Caches/cmux-next-ci/cmux-tui-cargo/<worker key>, where HQ's
# disk-pressure pass already bounds per-runner build trees (build-fleet/disk-pressure.sh:
# idle for 12 h it goes, and below the lend floor the least recently written go first).
# Here, another toolchain's tree goes when the helper runs, and a tree over 24 GiB starts
# over cold.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"

is_owned_mac=0
case "${RUNNER_NAME:-}" in *-glaeda|*-glaeda-*) is_owned_mac=1 ;; esac
if [ "$is_owned_mac" = 0 ] && [ "${RUNNER_OS:-$(uname -s | sed 's/^Darwin$/macOS/')}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ] && [ -n "${RUNNER_NAME:-}" ] && [[ "${RUNNER_NAME}" != blacksmith-* ]] && [[ "${RUNNER_NAME}" != "GitHub Actions"* ]] && [[ "${RUNNER_ENVIRONMENT:-self-hosted}" == self-hosted ]]; then
  is_owned_mac=1
fi
if [ "$is_owned_mac" != 1 ]; then
  printf '%s\n' "$repo_root/cmux-tui/target"
  exit 0
fi

# RUNNER_NAME isolates the host's concurrent runner slots: one runner runs one job at a
# time, so no other job writes this tree while this one builds. Cargo's fingerprints hold
# absolute source paths, so a workspace move is a new tree.
worker_key="$(printf '%s\n' "${RUNNER_NAME:?}" "$repo_root" | shasum -a 256 | cut -c1-16)"
# Keyed by the pinned toolchain file, not `rustc -vV`, so the job can pick the target
# before the toolchain is installed. The selected Xcode (its path, version and SDK build)
# covers the C compiler and SDK that build scripts use, which Cargo's fingerprints do not see.
# Probe Xcode/SDK metadata in parallel to cut serial macOS subprocess latency.
probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tui-warm-probe.XXXXXX")"
trap 'rm -rf -- "$probe_dir"' EXIT
if [[ -n "${DEVELOPER_DIR:-}" ]]; then
  printf '%s' "$DEVELOPER_DIR" > "$probe_dir/dev"
  p_dev=""
else
  (xcode-select -p 2>/dev/null || echo none) > "$probe_dir/dev" &
  p_dev=$!
fi
(xcodebuild -version 2>/dev/null || echo none) > "$probe_dir/xcode" &
p_xcode=$!
(xcrun --sdk macosx --show-sdk-build-version 2>/dev/null || echo none) > "$probe_dir/sdk" &
p_sdk=$!
[[ -z "$p_dev" ]] || wait "$p_dev" || true
wait "$p_xcode" || true
wait "$p_sdk" || true
developer_dir="$(cat "$probe_dir/dev")"
xcode_version="$(cat "$probe_dir/xcode")"
sdk_build="$(cat "$probe_dir/sdk")"
rm -rf -- "$probe_dir"
trap - EXIT
toolchain_key="$( { cat "$repo_root/cmux-tui/rust-toolchain.toml"; uname -m; echo "$developer_dir";
  echo "$xcode_version"; echo "$sdk_build"; } | shasum -a 256 | cut -c1-16)"
cargo_root="${HOME:?}/Library/Caches/cmux-next-ci/cmux-tui-cargo"
worker_root="$cargo_root/$worker_key"
target="$worker_root/rust-$toolchain_key"
mkdir -p "$worker_root"

# Remove stale toolchain targets in parallel while checking current target size.
rm_pids=()
for previous in "$worker_root"/rust-*; do
  [[ "$previous" != "$target" && -d "$previous" && ! -L "$previous" ]] || continue
  echo "removing another toolchain's cmux-tui target: $previous" >&2
  rm -rf -- "$previous" &
  rm_pids+=($!)
done

limit_gib="${CMUX_TUI_WARM_TARGET_MAX_GIB:-24}"
was_oversized=0
if [[ -d "$target" ]]; then
  size_kib="$(du -sk "$target" | cut -f1)"
  if (( size_kib > limit_gib * 1024 * 1024 )); then
    echo "kept cmux-tui target over $limit_gib GiB; building cold: $target" >&2
    rm -rf -- "$target"
    was_oversized=1
  fi
fi
for pid in "${rm_pids[@]+"${rm_pids[@]}"}"; do
  wait "$pid" || true
done

# When a runner slot has no warm target yet (fresh slot or evicted after 12h idle),
# seed it from the newest unlocked sibling slot with the exact same toolchain key on
# the same volume using copy-on-write (APFS `cp -c` on macOS, `--reflink=auto` on Linux).
# Holding a non-blocking shared flock on the sibling's `.cargo-lock` guarantees we never
# clone a tree while another Cargo build is actively writing to it.
seed_from_sibling() {
  [[ "${CMUX_TUI_WARM_TARGET_SEED_SIBLING:-1}" == "1" ]] || return 0
  (( was_oversized == 0 )) || return 0
  [[ ! -e "$target" ]] || return 0
  python3 - "$cargo_root" "$worker_root" "$target" "$toolchain_key" "$limit_gib" <<'PY' || true
import fcntl
import os
import pathlib
import platform
import shutil
import subprocess
import sys

cargo_root = pathlib.Path(sys.argv[1])
worker_root = pathlib.Path(sys.argv[2])
target = pathlib.Path(sys.argv[3])
toolchain_key = sys.argv[4]
limit_kib = int(sys.argv[5]) * 1024 * 1024

candidates = []
for slot_dir in cargo_root.iterdir():
    if slot_dir == worker_root or slot_dir.is_symlink() or not slot_dir.is_dir():
        continue
    cand = slot_dir / f"rust-{toolchain_key}"
    if cand.is_symlink() or not cand.is_dir():
        continue
    if not ((cand / "debug" / "deps").is_dir() or (cand / "release" / "deps").is_dir()):
        continue
    try:
        mtime = cand.stat().st_mtime
    except OSError:
        continue
    candidates.append((mtime, cand))

candidates.sort(key=lambda item: item[0], reverse=True)
if not candidates:
    sys.exit(0)

is_darwin = platform.system() == "Darwin"
stage = worker_root / f".seed-tmp.{os.getpid()}"

for _, cand in candidates:
    lock_file = cand / ".cargo-lock"
    lock_fd = None
    try:
        # Acquire non-blocking shared flock BEFORE walking the candidate with `du -sk`,
        # so an actively-building sibling is skipped in <1 ms instead of scanning tens of GiB.
        if lock_file.exists() and not lock_file.is_symlink():
            lock_fd = os.open(lock_file, os.O_RDONLY)
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
        try:
            du = subprocess.run(["du", "-sk", str(cand)], capture_output=True, text=True, check=False)
            if du.returncode != 0:
                continue
            size_kib = int(du.stdout.split()[0])
            if size_kib > limit_kib:
                continue
        except (OSError, ValueError, IndexError):
            continue
        if stage.exists():
            shutil.rmtree(stage, ignore_errors=True)
        cmd = ["cp", "-c", "-R", "-p", str(cand), str(stage)] if is_darwin else ["cp", "--reflink=auto", "-a", str(cand), str(stage)]
        res = subprocess.run(cmd, capture_output=True, check=False)
        if res.returncode != 0:
            shutil.rmtree(stage, ignore_errors=True)
            continue
    finally:
        if lock_fd is not None:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(lock_fd)

    # Drop Cargo lock and incremental state from the clone so the new slot starts clean.
    for sub in (".cargo-lock", "debug/incremental", "release/incremental"):
        p = stage / sub
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p, ignore_errors=True)
        elif p.exists() or p.is_symlink():
            try:
                p.unlink()
            except OSError:
                pass
    try:
        stage.rename(target)
        print(f"seeded cmux-tui warm target via CoW from sibling: {cand}", file=sys.stderr)
        sys.exit(0)
    except OSError:
        shutil.rmtree(stage, ignore_errors=True)
PY
}

seed_from_sibling
mkdir -p "$target"
# The runner hook counts what the job writes here in the job's disk size only when the job names the folder
# (glaeda-cmux-runner-hook, JOB_BUILD_DIRS). After the seed: a clone is not something the build wrote.
if [[ -n "${RUNNER_TEMP:-}" && -d "$RUNNER_TEMP" ]]; then
  printf '%s\n' "$target" >> "$RUNNER_TEMP/glaeda-build-dirs" || true
fi
printf '%s\n' "$target"
