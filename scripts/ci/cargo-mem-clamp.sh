#!/usr/bin/env bash
# cargo-mem-clamp.sh: installed as `cargo` first on PATH by fast-checks.yml's Run fast checks step. It lowers a
# CARGO_BUILD_JOBS the dispatched command exported to what this slot's memory holds, then runs the real cargo.
# Why: a pool slot sees every host thread under a small cgroup v2 memory.max (8 GiB on an elastic unit of a 96-thread
# host). The pool's job-start hook sizes `[build] jobs` to it (3 GiB a job), but a caller's own CARGO_BUILD_JOBS wins
# over that config, so a dispatch of `export CARGO_BUILD_JOBS=4; cargo clippy -p cmux-tui ...` ran four rustc in 8 GiB
# and the kernel SIGKILLed the acpmux rustc (run 47659653256, 2026-12-06). The acpmux and cmux-tui lib rustc each peak
# past 4 GiB, and the acpmux lib alone peaks at 12.9 GiB under the dev profile; run 47685331685 lost it at
# CARGO_BUILD_JOBS=2 in a 16 GiB slot beside a second rustc. So one job per CARGO_CLAMP_GIB_PER_JOB (16) GiB, as
# cmux-next-member-tests sizes it, at least 1. The count is
# only ever lowered: an unset CARGO_BUILD_JOBS stays unset (the hook's config sizes it) and a lower one is kept.
# Detector: the `cargo-mem-clamp:` line this prints to stderr when it lowers a count.
# CARGO_CLAMP_CGROUP_ROOT, CARGO_CLAMP_PROC_CGROUP and CARGO_CLAMP_MEMINFO move /sys/fs/cgroup, /proc/self/cgroup and
# /proc/meminfo for tests.
set -uo pipefail

self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
real=""
IFS=: read -ra dirs <<<"$PATH"
for d in "${dirs[@]}"; do
  [[ -n "$d" ]] || continue
  [[ "$(cd "$d" 2>/dev/null && pwd -P)" == "$self_dir" ]] && continue
  # The fast-checks test-exit witness precedes this shim on PATH. Calling it again loops back here.
  [[ -n "${FAST_CHECKS_TEST_EXITS:-}" && "$d" -ef "${FAST_CHECKS_TEST_EXITS%/*}/bin" ]] && continue
  if [[ -x "$d/cargo" ]]; then real="$d/cargo"; break; fi
done
[[ -n "$real" ]] || { echo "cargo-mem-clamp: no real cargo on PATH" >&2; exit 127; }

if [[ "${CARGO_BUILD_JOBS:-}" =~ ^[1-9][0-9]*$ ]]; then
  gib="${CARGO_CLAMP_GIB_PER_JOB:-16}"; [[ "$gib" =~ ^[1-9][0-9]*$ ]] || gib=16
  root="${CARGO_CLAMP_CGROUP_ROOT:-/sys/fs/cgroup}"
  min=""
  rel=$(awk -F: '$1 == "0" { print $3; exit }' "${CARGO_CLAMP_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null) || rel=""
  if [[ -n "$rel" ]]; then
    p="$root${rel%/}"
    while :; do
      v=$(cat "$p/memory.max" 2>/dev/null) || v=""
      if [[ "$v" =~ ^[0-9]+$ ]] && { [[ -z "$min" ]] || ((v < min)); }; then min=$v; fi
      [[ "$p" == "$root" || "$p" != */* ]] && break
      p="${p%/*}"; [[ "$p" == "$root"* ]] || break
    done
  fi
  total=$(awk '$1 == "MemAvailable:" { print $2 * 1024; exit }' "${CARGO_CLAMP_MEMINFO:-/proc/meminfo}" 2>/dev/null) || total=""
  if [[ "$total" =~ ^[0-9]+$ ]] && { [[ -z "$min" ]] || ((total < min)); }; then min=$total; fi
  if [[ -n "$min" ]]; then
    cap=$((min / 1073741824 / gib)); ((cap >= 1)) || cap=1
    if ((CARGO_BUILD_JOBS > cap)); then
      echo "cargo-mem-clamp: CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS lowered to $cap ($((min / 1073741824)) GiB of memory, $gib GiB a job)" >&2
      export CARGO_BUILD_JOBS="$cap"
    fi
  fi
fi
exec "$real" "$@"
