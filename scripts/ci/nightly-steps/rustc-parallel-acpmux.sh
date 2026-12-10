#!/bin/bash
# rustc-parallel-acpmux.sh: RUSTC_WRAPPER for the in-run cmux-tui client build (app-prefetch-pending-cmux-tui.sh,
# app-bundle-cmux-tui-client.sh). acpmux is one ~1M-line crate and most of a changed build; rustc's parallel frontend
# (-Zthreads=8) cuts its frontend about in half. Only the acpmux crate gets it, every other crate compiles unchanged.
# -Zthreads with incremental panics rustc 1.95 ("stealing value which is locked", mir_drops_elaborated_and_const_checked,
# 4 of 4 warm-changed builds on one Mac), so acpmux alone compiles non-incremental; a rustc panic (exit 101) reruns the
# same compile serially, so this never fails a build the plain compile would pass.
# One 30-core Mac, ba2183c843d9 -> e79216fb3834 (26 crates changed), 24 jobs, load 12-15: in-run profile 326 s (acpmux 298 s,
# frontend 210 s); -Zthreads=8 non-incremental 239 s (acpmux 196 s, frontend 100 s).
# CMUX_TUI_ACPMUX_THREADS=0 turns it off (a plain exec of rustc).
rustc="$1"; shift
threads="${CMUX_TUI_ACPMUX_THREADS:-8}"
acpmux=0; prev=""
for a in "$@"; do
  [ "$prev" = --crate-name ] && [ "$a" = acpmux ] && acpmux=1
  prev="$a"
done
[ "$acpmux" = 1 ] && [ "$threads" != 0 ] || exec "$rustc" "$@"
args=(); skip=0
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; case "$a" in incremental=*) continue ;; *) args+=(-C "$a"); continue ;; esac; fi
  case "$a" in -C) skip=1; continue ;; -Cincremental=*) continue ;; esac
  args+=("$a")
done
RUSTC_BOOTSTRAP=1 "$rustc" "${args[@]}" "-Zthreads=$threads" && exit 0
rc=$?
[ "$rc" = 101 ] || exit "$rc"
echo "rustc-parallel-acpmux.sh: rustc -Zthreads=$threads exited 101 on acpmux; compiling it again serially" >&2
exec "$rustc" "${args[@]}"
