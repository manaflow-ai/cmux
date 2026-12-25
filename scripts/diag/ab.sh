#!/usr/bin/env bash
# Temporary: the same loops on the code before and after the fixes, taking turns in one job.
set -uo pipefail
root="$PWD"; cd cmux-tui
export TMPDIR=/tmp CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next CARGO_INCREMENTAL=0 CARGO_NET_RETRY=10
"$root/scripts/ci/cmux-tui-test-target.sh" restore || true
build() { # package test out
  local b; b="$(cargo test --profile fast-test --locked -p "$1" --test "$2" --no-run --message-format=json 2>build.err | python3 -c "import json,sys
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get(\"executable\") and d.get(\"target\",{}).get(\"name\")==sys.argv[1]: print(d[\"executable\"])" "$2" | tail -1)"
  [ -x "$b" ] || { tail -40 build.err; echo "BUILD FAILED $3"; exit 2; }
  cp "$b" "$3"
}
out="$(mktemp -d "$PWD/ab.XXXXXX")"
build acpmux stand_in_tests "$out/trust-after"; build cmux-tui it "$out/budget-after"
(cd "$root" && patch -R -p1 --no-backup-if-mismatch < scripts/diag/skills.patch && patch -R -p1 --no-backup-if-mismatch < scripts/diag/tb.patch) || exit 2
build acpmux stand_in_tests "$out/trust-before"; build cmux-tui it "$out/budget-before"
echo "HOST cpus=$(nproc) load=$(cut -d" " -f1-3 /proc/loadavg)"
cc -shared -fPIC -O1 -o "$out/slow.so" "$root/scripts/diag/slowsync.c" -ldl || exit 2
declare -A ok bad
run() { # name crate prefix... -- args
  local name=$1 crate=$2 bin=$3 ms=$4; shift 4
  local pre=(); [ "$ms" = 0 ] || pre=(env LD_PRELOAD="$out/slow.so" DIAG_SYNC_MS="$ms" DIAG_SYNC_LOG="$out/sync.log")
  export ACPMUX_HOME="$(mktemp -d /tmp/acpmux-home.XXXXXX)" ACPMUX_SOCKET=""
  local s=$SECONDS r=ok
  (cd "crates/$crate" && timeout 300 ${pre[@]+"${pre[@]}"} "$bin" "$@" --nocapture) > run.log 2>&1 || r=FAIL
  if [ $r = ok ]; then ok[$name]=$((${ok[$name]:-0}+1)); else bad[$name]=$((${bad[$name]:-0}+1)); fi
  echo "RUN $name $r $((SECONDS-s))s load=$(cut -d" " -f1 /proc/loadavg)"
  [ $r = ok ] || grep -E "panicked|threads grew" run.log | cut -c1-240
  rm -rf "$ACPMUX_HOME"
}
for i in $(seq 12); do
  for v in before after; do
    run "trust600-$v" acpmux "$out/trust-$v" 600 cmux_next_
    run "trust1500-$v" acpmux "$out/trust-$v" 1500 cmux_next_
  done
done
for i in $(seq 40); do for v in before after; do run "budget-$v" cmux-tui "$out/budget-$v" 0 thread_budget::cmux_next; done; done
for n in trust600 trust1500 budget; do for v in before after; do echo "TOTAL $n-$v ok=${ok[$n-$v]:-0} fail=${bad[$n-$v]:-0}"; done; done
