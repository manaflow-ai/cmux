#!/usr/bin/env bash
# proof only: alloc_run.sh long-musl | long-glibc | parked | stream | stream-long
set -uo pipefail
mode="$1"; T="${RUNNER_TEMP:-/tmp}"; root="$(git rev-parse --show-toplevel)"; cd "$root"
export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_INCREMENTAL=0
ulimit -n 65536 || true
PUB=5c6407da879afa95e938837b316496268a277dfe
python3 scripts/measure/alloc_patch.py harness || exit 1
echo "MEMORY_ITEM thp=$(cat /sys/kernel/mm/transparent_hugepage/enabled) defrag=$(cat /sys/kernel/mm/transparent_hugepage/defrag) kernel=$(uname -r)"
build() { # name, extra
  local n="$1"; shift; local t=$SECONDS
  scripts/measure/infinite-items-linux.sh build-only "$@" > "$T/b-$n.log" 2>&1 || { tail -60 "$T/b-$n.log"; return 1; }
  local b; b="$(sed -n 's/^INFINITE-BUILD .*bin=//p' "$T/b-$n.log" | tail -1)"; mkdir -p "$T/$n"
  cp "$b/acpmux" "$b/cmux-tui" "$b/cmux-tui-host" "$T/$n/"
  for f in acpmux cmux-tui; do cp "$T/$n/$f" "$T/s"; strip "$T/s" 2>/dev/null; echo "ALLOC-SIZE $n $f stripped=$(stat -c %s "$T/s")"; done
  echo "ALLOC-BUILD $n seconds=$((SECONDS-t))"
}
published() { python3 - "$T/shipped" "$PUB" <<'P' || exit 1
import hashlib, json, os, sys, urllib.request
into, sha = sys.argv[1:3]; base = f"https://files.cmux.com/cmux-tui/{sha}/"
get = lambda name: urllib.request.urlopen(urllib.request.Request(base + name, headers={"User-Agent": "memory-item-nightly/1"}), timeout=120).read()
sums = json.loads(get("manifest.json"))["binaries"]; os.makedirs(into)
for name, local in {"cmux-tui-acpmux": "acpmux", "cmux-tui": "cmux-tui", "cmux-tui-host": "cmux-tui-host"}.items():
    name += "-x86_64-unknown-linux-musl"; body = get(name); assert hashlib.sha256(body).hexdigest() == sums[name], name
    open(f"{into}/{local}", "wb").write(body); os.chmod(f"{into}/{local}", 0o755); print("ALLOC-SIZE shipped", local, len(body))
P
}
jemalloc_build() { # the lock gains two crates, so --locked goes
  python3 scripts/measure/alloc_patch.py jemalloc && sed -i 's/ --locked / /g' scripts/measure/infinite-items-linux.sh && build jemalloc musl=1
}
wrap() { # name of-name env...
  local n="$1" of="$2"; shift 2; mkdir -p "$T/$n"
  for f in acpmux cmux-tui; do printf '#!/bin/sh\nexec env %s "%s" "$@"\n' "$*" "$T/$of/$f" > "$T/$n/$f"; chmod +x "$T/$n/$f"; done
}
items() { # arm tag args...
  local a="$1" t="$2"; shift 2; export JE_STATS="$T/je"; rm -f "$T"/je.*
  python3 scripts/measure/infinite-items.py --acpmux "$T/$a/acpmux" --tui "$T/$a/cmux-tui" "$@" 2>&1 | grep -E "SELF-|HOUR|INFINITE-(DAY|KEPT|OPEN|ERRORS|MACHINE)|PERF_ROW .*(mb_per_item|open)|opened in|Traceback|Error" | sed -u "s/^/$a $t /"
}
stream() { # arm tag seconds
  local a="$1" t="$2" s="$3" run="$T/cs-$1-$2"
  COORD_SIM_KEEP="$run" bash scripts/measure/coord-sim-linux.sh acpmux_bin="$T/$a/acpmux" seconds="$s" fanin=0 > "$T/cs.out" 2> "$T/cs.err" || tail -5 "$T/cs.err"
  python3 - "$T/cs.out" "$run" "$a" "$t" <<'P'
import json,sys
out,run,arm,t=sys.argv[1:5]
rep=next((json.loads(l) for l in open(out,errors="replace") if l.startswith("{") and '"coord-sim-run' in l),{})
pts=[(o["t_us"]/1e6,o["rss_kb"]/1024) for o in map(json.loads,open(run+"/proc.ndjson")) if o.get("role")=="daemon" and o.get("rss_kb")]
t0=pts[0][0]; pts=[(a-t0,b) for a,b in pts]; end=pts[-1][0]
def slope(a,b):
    s=[p for p in pts if a<=p[0]<=b]; n=len(s); mx=sum(p[0] for p in s)/n; my=sum(p[1] for p in s)/n
    return 60*sum((p[0]-mx)*(p[1]-my) for p in s)/sum((p[0]-mx)**2 for p in s)
near=lambda x:min(pts,key=lambda p:abs(p[0]-x))[1]
print("ALLOC-STREAM",arm,t,json.dumps({"rss_at":{int(end*k/10):round(near(end*k/10)) for k in range(1,11)},"peak":round(max(p[1] for p in pts)),"slope_q":[round(slope(end*k/4,end*(k+1)/4),2) for k in range(4)],"per_chat":(rep.get("per_chat") or {}).get("rss_mb"),"delivery_ms":rep.get("delivery_ms"),"attach_ms":rep.get("attach_ms"),"lost":(rep.get("events") or {}).get("lost")}),flush=True)
P
  rm -rf "$run"
}
case "$mode" in
  long-musl) published; items shipped long --counts 50,100,200 --days 10 ;;
  40d-shipped) published; items shipped long --counts 100 --days 40 ;;
  seed-*) published; echo "SEED ${mode#seed-} free memory: $(free -g | sed -n 2p)"
    [ "$(free -g | awk 'NR==2{print $7}')" -ge 8 ] || { echo "less than 8 GiB free: not started"; exit 1; }
    git diff --quiet -- cmux-tui || exit 1; python3 scripts/measure/hour_patch.py counter && build counted musl=1 && python3 scripts/measure/hour_patch.py harness || exit 1
    export RUN_SEED="${mode#seed-}" MI_LIVE="$T/mi-live"
    for a in shipped counted; do items "$a" "s$RUN_SEED" --counts 100 --days 40 & done; wait ;;
  40d-nothp) published; wrap nothp shipped MIMALLOC_ALLOW_THP=0; items nothp long --counts 100 --days 40 ;;
  screen) published
    wrap reclaim shipped MIMALLOC_PAGE_RECLAIM_ON_FREE=1; wrap reclaimall shipped MIMALLOC_PAGE_RECLAIM_ON_FREE=1 MIMALLOC_PAGE_CROSS_THREAD_MAX_RECLAIM=-1
    wrap noreclaim shipped MIMALLOC_PAGE_RECLAIM_ON_FREE=-1; wrap ondemand shipped MIMALLOC_PAGE_COMMIT_ON_DEMAND=1
    wrap noarena shipped MIMALLOC_DISALLOW_ARENA_ALLOC=1; wrap candidates shipped MIMALLOC_PAGE_MAX_CANDIDATES=16; wrap stats shipped MIMALLOC_SHOW_STATS=1
    for r in 1 2 3; do for a in shipped reclaim reclaimall noreclaim ondemand noarena candidates stats; do
      ( x=(); [ $a = stats ] && x=(--keep --root-dir "$T/kept$r") && mkdir -p "$T/kept$r"; items "$a" "r$r" --counts 100 --days 3 ${x[@]+"${x[@]}"} > "$T/o-$a-$r" ) & done; wait
      cat "$T"/o-*-$r; for f in "$T/kept$r"/inf*/tui.log; do echo "STATS r$r $f"; grep -vE "^\s*$" "$f" | tail -75 | cut -c1-150 | sed "s/^/STATS /"; done; done ;;
  thp-short) published; wrap nothp shipped MIMALLOC_ALLOW_THP=0
    for r in 1 2 3 4 5 6; do for a in shipped nothp; do items "$a" "r$r" --counts 100 --days 1 --open-probe 32; done; done ;;
  thp-long) published; wrap nothp shipped MIMALLOC_ALLOW_THP=0; for a in nothp shipped; do items "$a" long --counts 50,100,200 --days 10; done ;;
  thp-stream) published; wrap nothp shipped MIMALLOC_ALLOW_THP=0; for r in 1 2 3; do for a in shipped nothp; do stream "$a" "r$r" 600; done; done ;;
  long-glibc) build glibc; items glibc long --counts 50,100,200 --days 10 ;;
  parked)
    published; build glibc || exit 1; build mimalloc musl=1 || exit 1; jemalloc_build || exit 1
    wrap jemalloc-lean jemalloc _RJEM_MALLOC_CONF=narenas:4,dirty_decay_ms:0,muzzy_decay_ms:0; wrap glibc-a4 glibc MALLOC_ARENA_MAX=4
    for r in 1 2 3 4 5; do for a in mimalloc jemalloc jemalloc-lean glibc glibc-a4; do items "$a" "r$r" --counts 100 --days 1 --open-probe 32; done; done ;;
  stream)
    published; build glibc || exit 1; jemalloc_build || exit 1
    wrap jemalloc-lean jemalloc _RJEM_MALLOC_CONF=narenas:4,dirty_decay_ms:0,muzzy_decay_ms:0; wrap glibc-a4 glibc MALLOC_ARENA_MAX=4
    for r in 1 2; do for a in shipped jemalloc jemalloc-lean glibc glibc-a4; do stream "$a" "r$r" 600; done; done ;;
  stream-long) published; stream shipped long 6000 ;;
esac
