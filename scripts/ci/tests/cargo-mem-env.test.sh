#!/usr/bin/env bash
# cargo-mem-env.sh: capped by memory, a single cargo build gets the jobs cap and the giant lock, so the acpmux and
# cmux_tui rustc never compile at once (relay journey run 46172359390: both SIGKILLed at -j2 in a 14 GiB slot).
# A fake cgroup tree, getconf and rustc stand in.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
env_sh="$here/../cargo-mem-env.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/cg/slot"
printf '#!/bin/sh\necho 8\n' > "$tmp/bin/getconf"; chmod +x "$tmp/bin/getconf"
echo "0::/slot" > "$tmp/proc-cgroup"
echo max > "$tmp/cg/memory.max"
echo $((14 * 1073741824)) > "$tmp/cg/slot/memory.max"
# A fake MemTotal too: cargo-mem-jobs.sh caps by MemTotal when it is under the cgroup's, so the runner's own RAM leaked
# in, and on a 31 GiB runner the uncapped case got -j5 and the lock (fast tier run 46252042197, base b341a7c3).
echo "MemTotal:       $((1024 * 1048576)) kB" > "$tmp/meminfo"
export PATH="$tmp/bin:$PATH" CARGO_GROUPS_CGROUP_ROOT="$tmp/cg" CARGO_GROUPS_PROC_CGROUP="$tmp/proc-cgroup" RUNNER_TEMP="$tmp"
export CARGO_GROUPS_MEMINFO="$tmp/meminfo"
unset CARGO_BUILD_JOBS RUSTC_WRAPPER CARGO_GROUPS_GIANTS CARGO_GROUPS_GIANT_LOCK CARGO_GROUPS_NO_GIANT_LOCK || true
fail() { echo "FAIL: $*"; exit 1; }

# 1. A 14 GiB cmux-linux slot: -j2 and the lock.
out=$(source "$env_sh" >/dev/null; echo "$CARGO_BUILD_JOBS|${RUSTC_WRAPPER:-}|${CARGO_GROUPS_GIANTS:-}")
[[ "$out" == "2|$here/../cargo-giant-lock.sh|acpmux cmux_tui cmux_tui_core" || "$out" == "2|$(cd "$here/.." && pwd)/cargo-giant-lock.sh|acpmux cmux_tui cmux_tui_core" ]] || fail "capped slot: $out"

# 2. The lock serializes two giants: fake rustc records start/end; acpmux and cmux_tui must not overlap.
cat > "$tmp/bin/fake-rustc" <<'R'
#!/bin/sh
for a; do [ "$p" = --crate-name ] && c=$a; p=$a; done
echo "start $c" >> "$LOG"; sleep 1; echo "end $c" >> "$LOG"
R
chmod +x "$tmp/bin/fake-rustc"
export LOG="$tmp/log"; : > "$LOG"
(
  source "$env_sh" >/dev/null
  "$RUSTC_WRAPPER" fake-rustc --crate-name acpmux & "$RUSTC_WRAPPER" fake-rustc --crate-name cmux_tui & wait
)
order=$(tr '\n' ' ' < "$LOG")
[[ "$order" == "start acpmux end acpmux start cmux_tui end cmux_tui " || "$order" == "start cmux_tui end cmux_tui start acpmux end acpmux " ]] || fail "giants overlapped: $order"
# A small crate does not wait.
: > "$LOG"
( source "$env_sh" >/dev/null; "$RUSTC_WRAPPER" fake-rustc --crate-name acpmux & sleep 0.2; "$RUSTC_WRAPPER" fake-rustc --crate-name serde & wait )
[[ "$(sed -n 2p "$LOG")" == "start serde" ]] || fail "small crate waited: $(tr '\n' ' ' < "$LOG")"

# 3. Memory to spare: no cap, no lock.
echo max > "$tmp/cg/slot/memory.max"
out=$(source "$env_sh" >/dev/null; echo "${CARGO_BUILD_JOBS:-unset}|${RUSTC_WRAPPER:-}")
[[ "$out" == "unset|" ]] || fail "uncapped: $out"

# 4. A caller's CARGO_BUILD_JOBS wins and adds no lock; CARGO_GROUPS_NO_GIANT_LOCK keeps the cap only.
echo $((14 * 1073741824)) > "$tmp/cg/slot/memory.max"
out=$(CARGO_BUILD_JOBS=5; source "$env_sh" >/dev/null; echo "$CARGO_BUILD_JOBS|${RUSTC_WRAPPER:-}")
[[ "$out" == "5|" ]] || fail "caller: $out"
out=$(CARGO_GROUPS_NO_GIANT_LOCK=1; source "$env_sh" >/dev/null; echo "$CARGO_BUILD_JOBS|${RUSTC_WRAPPER:-}")
[[ "$out" == "2|" ]] || fail "no lock: $out"

# 5. A caller's RUSTC_WRAPPER still runs, inside the lock.
printf '#!/bin/sh\necho inner >> "$LOG"\nexec "$@"\n' > "$tmp/bin/inner"; chmod +x "$tmp/bin/inner"
: > "$LOG"
( RUSTC_WRAPPER="$tmp/bin/inner"; source "$env_sh" >/dev/null; "$RUSTC_WRAPPER" fake-rustc --crate-name acpmux )
[[ "$(head -1 "$LOG")" == inner ]] || fail "inner wrapper: $(tr '\n' ' ' < "$LOG")"
# 6. cargo's jobserver fds reach a giant's rustc, unchanged. Two ways they were lost: the wrapper's Python child closed
#    every fd but the lock's (fds 13,16 on run 47235511266), and the lock was opened on fd 9 itself, replacing a
#    jobserver fd 9 (fds 8,9 on run 47244218153). Without the jobserver rustc ran its codegen on every host thread
#    and an 8 GiB slot SIGKILLed the acpmux lib. Fd 9 and fd 13 stand in for the jobserver pipes here.
# bash, not sh: dash (Linux's /bin/sh) cannot redirect from a fd above 9.
cat > "$tmp/bin/fd-rustc" <<'R'
#!/usr/bin/env bash
for fd in 9 13; do
  if line=$(eval "head -1 <&$fd" 2>/dev/null) && [ "${line%% *}" = MemTotal: ]; then echo "fd$fd ok" >> "$LOG"; else echo "fd$fd lost" >> "$LOG"; fi
done
R
chmod +x "$tmp/bin/fd-rustc"
: > "$LOG"
( source "$env_sh" >/dev/null; exec 9<"$tmp/meminfo" 13<"$tmp/meminfo"; "$RUSTC_WRAPPER" fd-rustc --crate-name acpmux )
( source "$env_sh" >/dev/null; exec 9<"$tmp/meminfo" 13<"$tmp/meminfo"; "$RUSTC_WRAPPER" fd-rustc --crate-name serde )
[[ "$(tr '\n' ' ' < "$LOG")" == "fd9 ok fd13 ok fd9 ok fd13 ok " ]] || fail "jobserver fds: $(tr '\n' ' ' < "$LOG")"
echo "cargo-mem-env: ok"
