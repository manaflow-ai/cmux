#!/usr/bin/env bash
# Temporary: ios_round_trip with and without the skills fix, taking turns in one job. The test runs
# the built cmux-tui program, so each turn puts that version's programs in place first.
set -uo pipefail
root="$PWD"; cd cmux-tui
export TMPDIR=/tmp CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next CARGO_INCREMENTAL=0 CARGO_NET_RETRY=10
"$root/scripts/ci/cmux-tui-test-target.sh" restore || true
out="$(mktemp -d "$PWD/ab.XXXXXX")"
build() { # version
  local b; b="$(cargo test --profile fast-test --locked -p cmux-tui --test it --no-run --message-format=json 2>build.err | python3 -c "import json,sys
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get(\"executable\") and d.get(\"target\",{}).get(\"name\")==\"it\": print(d[\"executable\"])" | tail -1)"
  [ -x "$b" ] || { tail -40 build.err; echo "BUILD FAILED $1"; exit 2; }
  prog="$(dirname "$(dirname "$b")")"; mkdir "$out/$1"; cp "$b" "$out/$1/it"; cp "$prog/cmux-tui" "$out/$1/cmux-tui"
  echo "BUILT $1 $(sha256sum < "$out/$1/cmux-tui" | cut -c1-12)"
}
build after
(cd "$root" && patch -R -p1 --no-backup-if-mismatch < scripts/diag/skills.patch) || exit 2
build before
echo "HOST cpus=$(nproc) load=$(cut -d" " -f1-3 /proc/loadavg)"
cc -shared -fPIC -O1 -o "$out/slow.so" "$root/scripts/diag/slowsync.c" -ldl || exit 2
declare -A ok bad
run() { # version ms
  local v=$1 ms=$2 pre=(); rm -f "$out/sync.log"
  [ "$ms" = 0 ] || pre=(env LD_PRELOAD="$out/slow.so" DIAG_SYNC_MS="$ms" DIAG_SYNC_LOG="$out/sync.log")
  cp "$out/$v/cmux-tui" "$prog/cmux-tui.new" && mv -f "$prog/cmux-tui.new" "$prog/cmux-tui"
  export ACPMUX_HOME="$(mktemp -d /tmp/acpmux-home.XXXXXX)" ACPMUX_SOCKET=""
  local s=$SECONDS r=ok n="ios$ms-$v"
  (cd crates/cmux-tui && timeout 300 ${pre[@]+"${pre[@]}"} "$out/$v/it" comment_threads_journey::cmux_next_comment_threads_journey::ios_round_trip --exact --nocapture) > run.log 2>&1 || r=FAIL
  grep -q "1 passed\|1 failed" run.log || r=NOTRUN
  if [ $r = ok ]; then ok[$n]=$((${ok[$n]:-0}+1)); else bad[$n]=$((${bad[$n]:-0}+1)); fi
  echo "RUN $n $r $((SECONDS-s))s syncs=$(cat "$out/sync.log" 2>/dev/null | wc -l)"
  [ $r = ok ] || grep -aE "panicked|did not come up|timed out" run.log | head -4 | cut -c1-260
  [ "$ms" = 600 ] && [ ! -e "$out/listed-$v" ] && { touch "$out/listed-$v"; sed -E "s/[0-9a-f]{8}-[0-9a-f-]{27}/UUID/g; s#/tmp/ctj-[0-9-]*/##" "$out/sync.log" | cut -c1-170 | sed "s/^/SYNC $v /"; }
  rm -rf "$ACPMUX_HOME"
}
for ms in 0 300 600 1500; do for i in $(seq 8); do for v in before after; do run $v $ms; done; done; done
for ms in 0 300 600 1500; do for v in before after; do n=ios$ms-$v; echo "TOTAL $n ok=${ok[$n]:-0} fail=${bad[$n]:-0}"; done; done
