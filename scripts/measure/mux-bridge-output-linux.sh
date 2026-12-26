#!/usr/bin/env bash
# What the client's mux bridge costs for large terminal output and for one key press
# (cmux-tui/crates/cmux-remote/tests/mux_bridge_output_bench.rs), alone on a Linux worker:
#   cmux-ci run --class exclusive --measurement --os linux \
#     --script scripts/measure/mux-bridge-output-linux.sh --ref SHA --key KEY [--arg runs=5] [--arg profile=1]
# runs=N rounds of every part; chunks=200,4096 bytes of text per output line; mb=50 per size; keys=2000.
# profile=1 adds a CPU profile of the bridge's thread on the first size (perf, frame pointers).
# Prints `MUX-BRIDGE {json}` rows. For before and after, run it at both commits on the same worker.
set -euo pipefail
runs=5 chunks=200,4096 mb=50 keys=2000 profile=0
for arg in "$@"; do
  case "$arg" in
    runs=*) runs="${arg#*=}" ;;
    chunks=*) chunks="${arg#*=}" ;;
    mb=*) mb="${arg#*=}" ;;
    keys=*) keys="${arg#*=}" ;;
    profile=*) profile="${arg#*=}" ;;
    *) echo "mux-bridge-output-linux.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ "$(uname -s)" == Linux ]] || { echo "mux-bridge-output-linux.sh: Linux only" >&2; exit 2; }
root="$(git rev-parse --show-toplevel)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
cd cmux-tui
build() {
  cargo test --locked --release -p cmux-remote --test mux_bridge_output_bench --no-run >"$out/build.log" 2>&1 \
    || { grep -E -A12 '^error' "$out/build.log" | head -n 80; exit 1; }
  cp "$(sed -n 's/.*Executable.*(\(.*\))$/\1/p' "$out/build.log" | tail -n 1)" "$out/$1"
}
build bench
echo "host $(nproc) cpus, load $(cut -d' ' -f1-3 /proc/loadavg)"
export MUX_BRIDGE_CHUNKS="$chunks" MUX_BRIDGE_MB="$mb" MUX_BRIDGE_KEYS="$keys"
for ((run = 1; run <= runs; run++)); do
  "$out/bench" --ignored --nocapture | grep -a '^MUX-BRIDGE'
done
echo "load after $(cut -d' ' -f1-3 /proc/loadavg)"
[[ "$profile" == 1 ]] || exit 0

perf=perf
if ! perf --version >/dev/null 2>&1; then
  find_perf() { ls -d /usr/lib/linux-tools/*/perf /usr/lib/linux-tools-*/perf 2>/dev/null | sort -V | tail -n 1; }
  perf="$(find_perf || true)"
  if [[ ! -x "$perf" ]]; then
    { sudo -n apt-get update -qq && sudo -n apt-get install -y -qq linux-tools-generic; } >/dev/null 2>&1 || true
    perf="$(find_perf || true)"
  fi
fi
[[ -n "$perf" ]] || { echo "no perf on this worker: no profile"; exit 1; }
as=(); sudo -n true 2>/dev/null && as=(sudo -n -E)
export CARGO_PROFILE_RELEASE_STRIP=false CARGO_PROFILE_RELEASE_DEBUG=line-tables-only RUSTFLAGS="${RUSTFLAGS:-} -C force-frame-pointers=yes"
build profiled
${as[@]+"${as[@]}"} env MUX_BRIDGE_CHUNKS="${chunks%%,*}" MUX_BRIDGE_KEYS=0 "$perf" record -e cpu-clock -F 499 --call-graph fp \
  -o "$out/perf.data" -- "$out/profiled" --ignored --nocapture >"$out/record.log" 2>&1 || { tail -n 5 "$out/record.log"; exit 1; }
report() { ${as[@]+"${as[@]}"} "$perf" report -i "$out/perf.data" --stdio --comm mux-bridge -g none "$@" 2>/dev/null | grep -E '^ +[0-9]'; }
echo "PROFILE self"; report --no-children --sort sym --percent-limit 0.7 | head -n 45 || true
echo "PROFILE with callees"; report --children --sort sym --percent-limit 2 | cut -c1-200 | head -n 90 || true
mkdir -p "$root/.build/artifacts"
${as[@]+"${as[@]}"} "$perf" script -i "$out/perf.data" --comm mux-bridge -F comm,tid,time,event,ip,sym 2>/dev/null | gzip >"$root/.build/artifacts/mux-bridge-stacks.gz"
