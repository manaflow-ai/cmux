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
build cmux-tui it "$out/budget-after"
sed -i "s/^    daemon.wait_until_started();/    let _ = Daemon::wait_until_started;/" crates/cmux-tui/tests/thread_budget.rs; grep -c "let _ = Daemon::wait" crates/cmux-tui/tests/thread_budget.rs || exit 2
build cmux-tui it "$out/budget-before"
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
for ms in 0 600 1500; do for i in $(seq $([ $ms = 0 ] && echo 40 || echo 8)); do for v in before after; do run "budget$ms-$v" cmux-tui "$out/budget-$v" $ms thread_budget::cmux_next; done; done; done
rm -f "$out/sync.log"; run "apply300-after" cmux-tui "$out/budget-after" 300 agent_update_journey::cmux_next_agent_update_owner_apply
grep -v "/state/" "$out/sync.log" | sed -E "s/[0-9a-f]{8}-[0-9a-f-]{27}/UUID/g; s#/tmp/auo-[0-9-]*/##" | cut -c1-170 | sed "s/^/SYNC /"
for n in budget0 budget600 budget1500; do for v in before after; do echo "TOTAL $n-$v ok=${ok[$n-$v]:-0} fail=${bad[$n-$v]:-0}"; done; done
