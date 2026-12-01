#!/usr/bin/env bash
# What the app FFI's load-time fixups cost (CMUX-631 dock-no-bounce, cmuxterm-hq#40694): builds
# libcmux_app_ffi.dylib twice from this checkout, with the two files the change touches taken from head and from base,
# counts each one's chained-fixup rebases (scripts/measure/ffi-fixups.py), then times dlopen of each in a
# fresh process, interleaved, N times: once idle, once while one busy loop per CPU runs (the duress row).
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/ffi-load-bench.sh \
#     --ref <a commit of feat-cmux-next> --arg=base=<sha> --arg=head=<sha> [--arg=runs=15] --timeout 3600
# Rows: FFI-FIXUPS side rebases=N binds=N; FFI-LOAD side load=idle|duress p50_us=N min_us=N n=N.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
base=""; head=""; runs=15
for a in "$@"; do case "$a" in base=*) base="${a#base=}" ;; head=*) head="${a#head=}" ;; runs=*) runs="${a#runs=}" ;; esac; done
work="$(mktemp -d "${TMPDIR:-/tmp}/ffi-load-bench.XXXXXX")"
busy=()
cleanup() { for p in "${busy[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
cd "$repo"
# shellcheck source=scripts/measure/fetch-commit.sh
source "$repo/scripts/measure/fetch-commit.sh"
[[ -n "$base" && -n "$head" ]] || { echo "ffi-load-bench: --arg=base=<sha> and --arg=head=<sha> (before and after the FFI change) are required" >&2; exit 2; }
measure_fetch_commit "$repo" "$base"
measure_fetch_commit "$repo" "$head"
touched=(cmux-tui/crates/cmux-action-catalog/build.rs cmux-tui/crates/cmux-action-catalog/src/strings.rs)
build() { # SIDE
  CMUX_APP_FFI_OUT="$work/$1-out" bash scripts/cmux-next/build-app-ffi.sh >&2
  cp "$work/$1-out/macos/libcmux_app_ffi.dylib" "$work/$1.dylib"
}
mkdir -p "$work/keep"
for f in "${touched[@]}"; do mkdir -p "$work/keep/$(dirname "$f")"; cp "$f" "$work/keep/$f"; done
for side in head base; do
  ref="$base"; [[ "$side" == head ]] && ref="$head"
  for f in "${touched[@]}"; do git show "$ref:$f" > "$f"; done
  build "$side"
done
for f in "${touched[@]}"; do cp "$work/keep/$f" "$f"; done
cat > "$work/dl.c" <<'C'
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <stdio.h>
int main(int argc, char **argv) {
  mach_timebase_info_data_t tb; mach_timebase_info(&tb);
  uint64_t t0 = mach_absolute_time();
  void *h = dlopen(argv[1], RTLD_NOW);
  uint64_t t1 = mach_absolute_time();
  if (!h) { fprintf(stderr, "%s\n", dlerror()); return 1; }
  printf("%llu\n", (unsigned long long)((t1 - t0) * tb.numer / tb.denom / 1000));
  return 0;
}
C
clang -O1 -o "$work/dl" "$work/dl.c"
for side in base head; do
  python3 -I scripts/measure/ffi-fixups.py "$work/$side.dylib" | sed -n 1p | sed "s/^/FFI-FIXUPS $side /"
done
measure() { # LOAD-LABEL
  for side in base head; do : > "$work/$side.$1"; done
  "$work/dl" "$work/base.dylib" >/dev/null; "$work/dl" "$work/head.dylib" >/dev/null # the first read of each file
  for ((i = 0; i < runs; i++)); do
    for side in base head; do "$work/dl" "$work/$side.dylib" >> "$work/$side.$1"; done
  done
  for side in base head; do
    sort -n "$work/$side.$1" | awk -v s="$side" -v l="$1" '{v[NR]=$1} END {printf "FFI-LOAD %s load=%s p50_us=%d min_us=%d n=%d\n", s, l, v[int((NR+1)/2)], v[1], NR}'
  done
}
measure idle
for ((c = 0; c < $(sysctl -n hw.ncpu); c++)); do ( while :; do :; done ) & busy+=("$!"); done
measure duress
