#!/usr/bin/env bash
# Peak RSS of the acpmux rustc (lib, then lib test at -j1, each alone) for one ACPMUX_TEST_SHARD, then its
# `--list` test count. usage: scripts/ci/acpmux-lib-test-peak.sh SHARD|unset (crates/acpmux/build.rs test_shards)
set -uo pipefail
shard="$1"
cd "$(git rev-parse --show-toplevel)/cmux-tui"
w="$(mktemp -d)"
cat > "$w/wrap" <<'PY'
#!/usr/bin/env python3
import sys, os, subprocess, resource, time
args = sys.argv[1:]
name = next((args[i + 1] for i, a in enumerate(args) if a == "--crate-name" and i + 1 < len(args)), "")
if name != "acpmux":
    os.execvp(args[0], args)
kind = "test" if "--test" in args else "lib"
t = time.time()
rc = subprocess.call(args, close_fds=False)
ru = resource.getrusage(resource.RUSAGE_CHILDREN)
with open(os.environ["PEAK_LOG"], "a") as f:
    f.write(f"acpmux {kind} maxrss_gib={ru.ru_maxrss/1048576:.2f} wall_s={time.time()-t:.1f} rc={rc}\n")
sys.exit(rc)
PY
chmod +x "$w/wrap"
# cargo runs RUSTC_WRAPPER as one path (no arguments), so the wrapper is an executable file.
export PEAK_LOG="$w/peak.log" RUSTC_WRAPPER="$w/wrap"
export CARGO_INCREMENTAL=0 CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next
export CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG=0 CARGO_PROFILE_DEV_PACKAGE_ACPMUX_CODEGEN_UNITS=16
unset CMUX_ZIG ZIG
if [[ "$shard" == unset ]]; then unset ACPMUX_TEST_SHARD; else export ACPMUX_TEST_SHARD="$shard"; fi
echo "head $(git rev-parse HEAD) shard=$shard nproc=$(nproc) memmax=$(cat /sys/fs/cgroup$(awk -F: '$1=="0"{print $3}' /proc/self/cgroup)/memory.max 2>/dev/null) memtotal_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo)"
# Dependencies first at full width, so only the acpmux rustc run at -j1 (each alone).
cargo build -p acpmux --lib --locked 2>&1 | tail -3
rm -f "$PEAK_LOG"
cargo test -p acpmux --lib --locked --no-run -j1 2>&1 | tail -5; build=${PIPESTATUS[0]}
echo "PEAK shard=$shard build_rc=$build"; sed "s/^/PEAK shard=$shard /" "$PEAK_LOG"
if [[ "$build" == 0 ]]; then
  n=$(cargo test -p acpmux --lib --locked -j1 -- --list 2>/dev/null | grep -c ': test$')
  echo "COUNT shard=$shard tests=$n"
fi
exit "$build"
