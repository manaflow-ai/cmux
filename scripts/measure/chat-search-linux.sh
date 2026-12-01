#!/usr/bin/env bash
# The Cmd-K chats page's search typed a key at a time on 2,000 chats, on Linux (cmuxterm-hq goal
# chat-history-search): the release acpmux test cmux-tui/crates/acpmux/tests/chats_search_bench.rs. Run at a
# pushed head:
#   cmux-ci test --setup rust -- 'scripts/measure/chat-search-linux.sh [chats=2000] [mib=1]'
#   mib: the fixture's size factor (1 is the measured store sizes, about 4.4 GB at 2,000 chats).
#   chat-search-linux.sh build-only: only the release build (the perf cron builds under a cap of its own).
#   cpus=N: run the bench pinned to the first N CPUs (taskset), so one job can time the pass at 2, 4 and 8 cores
#   and tell a runner with fewer cores from a slower pass (the search threads up to 8 ways, chats/text.rs).
# Prints the host's CPU count and model first: the perf cron's runner and the fleet's differ, and a row's value
# alone cannot say which one it was timed on.
# Prints the bench's lines, PERF_ROW ones among them, then the rows as one JSON object ({"rows": [...]}) on a
# line of its own: the report perf-cron.py's Linux part reads (its rows are webui.chat_search.*).
set -euo pipefail
chats=2000
mib=1
build_only=0
cpus=
for arg in "$@"; do
  case "$arg" in
    chats=*) chats="${arg#chats=}" ;;
    mib=*) mib="${arg#mib=}" ;;
    build-only) build_only=1 ;;
    cpus=*) cpus="${arg#cpus=}" ;;
    *) echo "chat-search-linux.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
root="$(git rev-parse --show-toplevel)"
cd "$root"
# A bare runner (the perf cron's Linux part): the pinned Rust and the native build tools.
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
command -v clang >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq clang libclang-dev pkg-config; }
export PATH="$HOME/.cargo/bin:$PATH"
cd "$root/cmux-tui"
cargo test --locked --release -p acpmux --test chats_search_bench --no-run 2>&1 | tail -n 3
[[ "$build_only" == 1 ]] && exit 0
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
# The bench fails after printing its rows when a planted chat is not found: print the report anyway, so the miss
# is a number on the board, then exit with the bench's status.
host_cpus="$(nproc)"
model="$(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -n 1)"
pin=()
if [[ -n "$cpus" ]]; then
  [[ "$cpus" =~ ^[1-9][0-9]*$ ]] || { echo "chat-search-linux.sh: cpus=$cpus is not a count" >&2; exit 2; }
  (( cpus <= host_cpus )) || { echo "chat-search-linux.sh: cpus=$cpus is more than this host's $host_cpus" >&2; exit 2; }
  pin=(taskset -c "0-$((cpus - 1))")
fi
echo "host: $host_cpus CPUs (${model:-unknown model}), bench on ${cpus:-$host_cpus}, load $(cut -d' ' -f1-3 /proc/loadavg)"
status=0
CHAT_SEARCH_BENCH_CHATS="$chats" CHAT_SEARCH_BENCH_MIB="$mib" \
  ${pin[@]+"${pin[@]}"} cargo test --locked --release -p acpmux --test chats_search_bench -- --ignored --nocapture 2>&1 | tee "$out/bench.log" \
  || status=$?
python3 -c 'import json,sys
rows = [json.loads(l[len("PERF_ROW "):]) for l in open(sys.argv[1]) if l.startswith("PERF_ROW ")]
print(json.dumps({"rows": rows}))' "$out/bench.log"
exit "$status"
