#!/usr/bin/env bash
# One harness for every server class's real speed, so jobs are placed by measured speed and not by
# clock speed (Apple and Zen 4/5 cores differ a lot per GHz). Leo, 2026-11-29: "what do we know the
# speeds of the various servers are? like we have their clock speeds right so we more or less know
# and tbh it's clear in the pricing where we send our most core-sensitive jobs etc and where we stick
# the more ram hungry things". Sibling of compile-rate-bench.sh (whose lines hw_buy.py parses, so it
# keeps its own format); this one adds the single-thread unit, the 8-core warm pass and bandwidth.
#
# Units, each run `runs` times (default 3):
#   st        cold `cargo build --release -j 1 -p regex-automata` (with regex-syntax), one rustc at a
#             time: the single-thread time of a fixed compile unit
#   c8-cold   cold `cargo build --release -j 8 -p acpmux` (about 650 crates): the 8-core compile
#             most Mac jobs are (Leo: "99% of our mac related jobs take <8 cores")
#   c8-warm   after c8-cold, touch acpmux's crate root and rebuild at -j 8: the edit-compile loop
#   all-cold  cold `cargo build --release -j NCPU -p acpmux`: the full-machine compile
#   membw-1   STREAM-style triad, one process, GB/s (best pass)
#   membw-all the triad in NCPU processes at once over the same window, GB/s summed
# No compiler cache, no incremental state; dependencies are fetched first, untimed.
#
# Run alone on an idle worker (exclusive), one per class:
#   cmux-ci run --class exclusive --measurement --script scripts/measure/fleet-speed.sh --ref SHA \
#     --target-worker WORKER [--os linux] [--arg runs=3] [--arg units=st,c8-cold,...] \
#     --artifact .build/artifacts/fleet-speed.txt --timeout 7200
#
# Output (step log and .build/artifacts/fleet-speed.txt):
#   FLEET-SPEED-MACHINE host=<name> model=<model> chip="<brand>" ncpu=N pcores=N ecores=N mem_gib=N os=<v> arch=<a>
#   FLEET-SPEED-SOURCE sha=<commit> rustc="<version>"
#   FLEET-SPEED-LOAD before|after <load averages>
#   FLEET-SPEED unit=<unit> run=I jobs=N wall_s=X user_s=X sys_s=X load1=X   (compile units)
#   FLEET-SPEED unit=membw-1|membw-all run=I procs=N gbps=X load1=X             (bandwidth)
# load1 is read just before each unit, so a run on a host that was not idle shows it.
set -euo pipefail
export LC_ALL=C

ALL_UNITS="st,c8-cold,c8-warm,all-cold,membw-1,membw-all"

main() {
  # shellcheck source-path=SCRIPTDIR source=../cmux-next/lib/fleet-only.sh
  source "$(dirname "${BASH_SOURCE[0]}")/../cmux-next/lib/fleet-only.sh"

  local runs=3 units=$ALL_UNITS arg
  for arg in "$@"; do
    case "$arg" in
      runs=*) runs="${arg#runs=}" ;;
      units=*) units="${arg#units=}" ;;
      *) echo "fleet-speed.sh: unknown argument '$arg' (runs=N, units=$ALL_UNITS)" >&2; exit 2 ;;
    esac
  done
  [[ "$runs" =~ ^[1-9]$ ]] || { echo "fleet-speed.sh: runs must be 1-9 (got '$runs')" >&2; exit 2; }
  local u
  for u in ${units//,/ }; do
    [[ ",$ALL_UNITS," == *",$u,"* ]] || { echo "fleet-speed.sh: unknown unit '$u' ($ALL_UNITS)" >&2; exit 2; }
  done

  cmux_next_require_fleet fleet-speed.sh "cargo build --release and a memory bandwidth loop" "none (a measurement)" \
    "cmux-ci run --class exclusive --measurement --script scripts/measure/fleet-speed.sh --ref SHA --target-worker W"

  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
  [[ -f "$root/cmux-tui/Cargo.toml" ]] || { echo "fleet-speed.sh: no cmux-tui/Cargo.toml" >&2; exit 2; }
  mkdir -p "$root/.build/artifacts"
  report="$root/.build/artifacts/fleet-speed.txt"
  : >"$report"
  work="$root/.build/fleet-speed-work"
  target="$work/target"
  mkdir -p "$work"
  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT

  cd "$root/cmux-tui"
  local toolchain_cargo
  toolchain_cargo="$(rustup which cargo)"
  PATH="$(dirname "$toolchain_cargo"):$PATH"
  export PATH
  unset RUSTC_WRAPPER CARGO_BUILD_RUSTC_WRAPPER SCCACHE_DIR
  export CARGO_INCREMENTAL=0 CARGO_TARGET_DIR="$target"

  machine_line
  note "FLEET-SPEED-SOURCE sha=$(git rev-parse --short=11 HEAD) rustc=\"$(rustc --version)\""

  # Not --locked: a path crate's version bump can leave main's Cargo.lock one line behind (cmux-rd-host
  # 0.2.10 -> 0.2.11 on 2026-11-29), and a measurement must not fail on that. Cleanup restores the lock.
  cp Cargo.lock "$work/Cargo.lock.orig"
  cargo fetch >/dev/null 2>"$work/fetch.log" || { tail -n 20 "$work/fetch.log" >&2; exit 1; }

  note "FLEET-SPEED-LOAD before $(load)"
  local run
  for run in $(seq 1 "$runs"); do
    has st && compile st 1 "$run" -p regex-automata@0.4.18
    if has c8-cold || has c8-warm; then
      compile c8-cold 8 "$run" -p acpmux
      has c8-warm && warm "$run"
    fi
    has all-cold && compile all-cold "$ncpu" "$run" -p acpmux
  done
  if has membw-1 || has membw-all; then
    build_triad
    for run in $(seq 1 "$runs"); do
      has membw-1 && membw membw-1 1 "$run"
      has membw-all && membw membw-all "$ncpu" "$run"
    done
  fi
  note "FLEET-SPEED-LOAD after $(load)"
}

has() { [[ ",$units," == *",$1,"* ]]; }

machine_line() {
  local os host model chip mem_gib arch
  os="$(uname -s)"
  arch="$(uname -m)"
  host="${CMUX_CI_WORKER:-$(hostname -s 2>/dev/null || hostname)}"
  host="$(printf '%s' "${host%%.*}" | tr '[:upper:]' '[:lower:]')"
  if [[ "$os" == Darwin ]]; then
    model="$(sysctl -n hw.model)"
    chip="$(sysctl -n machdep.cpu.brand_string)"
    ncpu="$(sysctl -n hw.ncpu)"
    pcores="$(sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || echo "$ncpu")"
    ecores="$(sysctl -n hw.perflevel1.logicalcpu 2>/dev/null || echo 0)"
    mem_gib=$(( $(sysctl -n hw.memsize) / 1073741824 ))
    os="$(sw_vers -productVersion)"
  else
    model="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || echo unknown)"
    chip="$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -n 1)"
    [[ -n "$chip" ]] || chip="$(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1)"
    ncpu="$(nproc)"
    pcores="$ncpu"
    ecores=0
    mem_gib=$(( $(sed -n 's/^MemTotal: *\([0-9]*\) kB/\1/p' /proc/meminfo) / 1048576 ))
    os="$(uname -r)"
  fi
  mem_total_gib=$mem_gib
  note "FLEET-SPEED-MACHINE host=$(field "$host") model=$(field "$model") chip=\"$chip\" ncpu=$ncpu pcores=$pcores ecores=$ecores mem_gib=$mem_gib os=$(field "$os") arch=$arch"
}

load() {
  if [[ -r /proc/loadavg ]]; then cut -d' ' -f1-3 /proc/loadavg; else sysctl -n vm.loadavg | tr -d '{}' | xargs; fi
}

# One clean release build: UNIT JOBS RUN CARGO-ARGS...; the shell's `time` gives real, user, sys.
compile() {
  local unit=$1 jobs=$2 run=$3 times
  shift 3
  rm -rf "$target"
  local load1
  load1="$(load | cut -d' ' -f1)"
  local TIMEFORMAT='%R %U %S'
  times="$( { time cargo build --release --offline -j "$jobs" "$@" >/dev/null 2>"$work/build.log"; } 2>&1 )" || {
    tail -n 40 "$work/build.log" >&2
    echo "fleet-speed.sh: cargo build $* -j $jobs failed" >&2
    exit 1
  }
  local wall user sys
  read -r wall user sys < <(printf '%s\n' "$times")
  note "FLEET-SPEED unit=$unit run=$run jobs=$jobs wall_s=$wall user_s=$user sys_s=$sys load1=$load1"
}

# The edit loop on top of the c8-cold target: touch acpmux's crate root, rebuild at -j 8.
warm() {
  local run=$1 times src load1
  load1="$(load | cut -d' ' -f1)"
  for src in crates/acpmux/src/main.rs crates/acpmux/src/lib.rs; do
    [[ -f "$src" ]] && touch "$src"
  done
  local TIMEFORMAT='%R %U %S'
  times="$( { time cargo build --release --offline -j 8 -p acpmux >/dev/null 2>"$work/build.log"; } 2>&1 )" || {
    tail -n 40 "$work/build.log" >&2
    echo "fleet-speed.sh: warm rebuild failed" >&2
    exit 1
  }
  local wall user sys
  read -r wall user sys < <(printf '%s\n' "$times")
  note "FLEET-SPEED unit=c8-warm run=$run jobs=8 wall_s=$wall user_s=$user sys_s=$sys load1=$load1"
}

# A STREAM-style triad (a = b + s*c) in C. Each process fills its arrays, waits for a shared start
# time, then runs passes for a fixed window and prints bytes moved (24 per element per pass) and the
# window's length; the shell sums GB/s across processes whose windows coincide.
build_triad() {
  cat >"$work/triad.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_REALTIME, &t); return t.tv_sec + t.tv_nsec / 1e9; }
int main(int argc, char **argv) {
  size_t n = strtoull(argv[1], 0, 10);
  double start = atof(argv[2]), window = atof(argv[3]);
  double *a = malloc(n * sizeof *a), *b = malloc(n * sizeof *b), *c = malloc(n * sizeof *c);
  if (!a || !b || !c) return 1;
  for (size_t i = 0; i < n; i++) { a[i] = 0; b[i] = 1; c[i] = 2; }
  while (now() < start) usleep(1000);
  double t0 = now(), t1 = t0, s = 3.0; long passes = 0;
  while (t1 - t0 < window) {
    for (size_t i = 0; i < n; i++) a[i] = b[i] + s * c[i];
    passes++; t1 = now();
  }
  printf("%.0f %.6f %.3f\n", (double)passes * n * 24.0, t1 - t0, a[n / 2]);
  return 0;
}
C
  cc -O2 -o "$work/triad" "$work/triad.c"
}

# PROCS copies: each array is a share of a budget (3 GiB under 64 GiB of RAM, else 8 GiB), never under
# 16 MiB, so the working set is far past every cache we own.
membw() {
  local unit=$1 procs=$2 run=$3 budget_mib=3072 per n start i load1
  load1="$(load | cut -d' ' -f1)"
  (( mem_total_gib >= 64 )) && budget_mib=8192
  per=$(( budget_mib / procs / 3 ))
  (( per < 16 )) && per=16
  (( procs == 1 && per > 512 )) && per=512
  n=$(( per * 1048576 / 8 ))
  start=$(( $(date +%s) + 3 + procs / 32 ))
  for i in $(seq 1 "$procs"); do
    "$work/triad" "$n" "$start" 4 >"$work/triad.$i.out" &
  done
  wait
  local gbps
  gbps="$(cat "$work"/triad.*.out | awk '{ s += $1 / $2 } END { printf "%.1f", s / 1e9 }')"
  rm -f "$work"/triad.*.out
  note "FLEET-SPEED unit=$unit run=$run procs=$procs gbps=$gbps load1=$load1"
}

field() {
  case "$1" in
    *[[:space:]]*) printf '"%s"' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

note() { printf '%s\n' "$*" | tee -a "$report"; }

# shellcheck disable=SC2317 # run by the EXIT trap
cleanup() {
  [[ -n "${work:-}" ]] || return 0
  [[ -f "$work/Cargo.lock.orig" ]] && cp "$work/Cargo.lock.orig" "$root/cmux-tui/Cargo.lock"
  rm -rf "$work"
}

report=/dev/null
work=""
target=""
root=""
ncpu=1
pcores=1
ecores=0
mem_total_gib=0
main "$@"; exit $?
