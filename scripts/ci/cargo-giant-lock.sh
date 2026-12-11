#!/usr/bin/env bash
# rustc wrapper for scripts/ci/cargo-groups.sh (GIANTS_ONE_AT_A_TIME): cargo runs `RUSTC_WRAPPER rustc ARGS`.
# A crate named in CARGO_GROUPS_GIANTS (crate names, space separated) compiles only while it holds an flock on
# CARGO_GROUPS_GIANT_LOCK, so two giants never compile at once; every other crate runs at once as before.
# CARGO_GROUPS_INNER_WRAPPER, when set, is a wrapper the caller had in RUSTC_WRAPPER: it still runs.
set -uo pipefail

inner=()
[[ -n "${CARGO_GROUPS_INNER_WRAPPER:-}" ]] && inner=("$CARGO_GROUPS_INNER_WRAPPER")

crate="" prev=""
for a in "$@"; do
  [[ "$prev" == --crate-name ]] && { crate=$a; break; }
  prev=$a
done

if [[ -n "$crate" && -n "${CARGO_GROUPS_GIANT_LOCK:-}" && " ${CARGO_GROUPS_GIANTS:-} " == *" $crate "* ]]; then
  # The lock takes the lowest fd from 10 that is not open, never a fixed number: cargo's jobserver fds are whatever
  # cargo got (8,9 and 13,16 seen on fleet runners), and `exec 9>>LOCK` replaced the jobserver's fd 9 with the lock
  # file, so rustc lost the jobserver ("fd 9 ... is not a pipe") even where nothing closed it. A loop, not
  # `exec {var}>>`, because macOS's /bin/bash 3.2 has no {var} redirection.
  lock_fd=10
  while { true >&"$lock_fd"; } 2>/dev/null || { true <&"$lock_fd"; } 2>/dev/null; do lock_fd=$((lock_fd + 1)); done
  # CARGO_GROUPS_GIANT_SLOTS (default 1): how many giants may compile at once, each holding one of the lock files
  # LOCK, LOCK.1, ... LOCK.(N-1). The caller sizes it from memory: the cmux_next_ member tests on a 92 GiB host ran
  # acpmux, cmux-tui-core and cmux-tui (peaks 12.3, 5.3, 5.5 GiB) strictly one after another, waited 254 + 196 + 381 s
  # on this lock and ran past their 2700 s bound still compiling (step 551aec026056, cmux#80165, 2026-12-11).
  slots="${CARGO_GROUPS_GIANT_SLOTS:-1}"
  [[ "$slots" =~ ^[1-9][0-9]*$ ]] || slots=1
  start=$(date +%s)
  if ((slots == 1)); then
    eval "exec $lock_fd>>\"\$CARGO_GROUPS_GIANT_LOCK\""
    flock "$lock_fd"
  else
    got=""
    while [[ -z "$got" ]]; do
      for ((slot = 0; slot < slots; slot++)); do
        file="$CARGO_GROUPS_GIANT_LOCK"; ((slot == 0)) || file="$CARGO_GROUPS_GIANT_LOCK.$slot"
        eval "exec $lock_fd>>\"\$file\""
        if flock -n "$lock_fd"; then got=1; break; fi
        eval "exec $lock_fd>&-"
      done
      [[ -n "$got" ]] || sleep 1
    done
  fi
  waited=$(($(date +%s) - start))
  ((waited < 1)) || echo "cargo groups: $crate waited ${waited} s for the other giant (GIANTS_ONE_AT_A_TIME)" >&2
  # Peak RSS: each giant's rustc runs as a child and the wrapper prints its peak resident memory and wall time, so
  # a leg says how much a giant holds (the 16 GiB CARGO_GROUPS_GIANT_GIB reserve and the thin legs' incremental-off
  # choice, cmux#65225, are both sized from that peak; no leg printed it). The child holds the lock fd, so
  # the lock is released when rustc exits, as before. Without python3 the wrapper execs rustc as it did.
  # close_fds=False: rustc inherits every fd the wrapper got, as the exec path does. cargo hands rustc its
  # jobserver as two pipe fds named in CARGO_MAKEFLAGS (--jobserver-auth=R,W); with pass_fds=(9,) alone Python
  # closed them, rustc warned "failed to connect to jobserver ... Bad file descriptor" and fell back to a jobserver
  # of its own sized by the host's threads, so -j1 no longer bounded the giant's codegen threads. Gateway E2E on
  # feat-cmux-next, run 47235511266 (2026-12-04): CARGO_BUILD_JOBS=1 in an 8 GiB slot of a 192-thread host, the
  # debug acpmux lib (opt-level 0, 256 codegen units) peaked at 7684 MiB and was SIGKILLed.
  if command -v python3 >/dev/null; then
    exec python3 -c '
import os, resource, signal, subprocess, sys, time
crate, cmd = sys.argv[1], sys.argv[2:]
t = time.monotonic()
rc = subprocess.call(cmd, close_fds=False)
peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // 1024
print(f"cargo groups: {crate} rustc peak RSS {peak} MiB, {time.monotonic() - t:.0f} s (exit {rc})", file=sys.stderr)
if rc < 0:
    # Die by the same signal: cargo then reports "signal: 9, SIGKILL" and OOM_RERUN_ALONE still matches.
    if -rc not in (signal.SIGKILL, signal.SIGSTOP):
        signal.signal(-rc, signal.SIG_DFL)
    os.kill(os.getpid(), -rc)
sys.exit(rc)
' "$crate" ${inner[@]+"${inner[@]}"} "$@"
  fi
  # The lock is released when this process, the one rustc runs in, exits.
  exec ${inner[@]+"${inner[@]}"} "$@"
fi
exec ${inner[@]+"${inner[@]}"} "$@"
