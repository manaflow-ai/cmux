#!/usr/bin/env bash
# Every --load-qos arm of scripts/measure/replay-under-load.sh in one step on one machine, back to back:
# default, utility, background, then default again (the repeat says whether the machine drifted between arms).
# One fleet step instead of four: the exclusive class queues each step for hours (p90 13 h on 2026-11-29), and four
# steps pinned to one Mac waited 4 h and had not started when one step could have run every arm.
#
#   scripts/measure/replay-qos-sweep.sh [--out-dir DIR] [--arms default,utility,background,default] [replay-under-load.sh args...]
#
# Writes DIR/ARM-N.json (each a perf-vm-replay/v1 reading) and DIR/sweep.json: {"schema":"perf-vm-qos-sweep/v1",
# "arms":[reading, ...]} in run order (default DIR artifacts/replay-under-load). Exit 0 when every arm read, 1 when
# any arm failed (its reading carries `error`), 2 on bad arguments.
set -uo pipefail
# realpath -m is GNU-only: macOS's realpath takes only -q, so a Mac fleet step died at its first path flag
# (2026-11-30, step 5ca89cc230ba3684342d935c: "realpath: illegal option -- m"). Python's realpath resolves a
# path that need not exist, as -m does, on both.
realpath_m() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
root="$(git rev-parse --show-toplevel)"
dir="$root/artifacts/replay-under-load"
arms="default,utility,background,default"
pass=()
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir) dir="$(realpath_m "$2")"; shift 2 ;;
    --arms) arms="$2"; shift 2 ;;
    --out|--load-qos) echo "replay-qos-sweep.sh: $1 is set per arm; use --out-dir and --arms" >&2; exit 2 ;;
    *) pass+=("$1"); shift ;;
  esac
done
IFS=, read -r -a list < <(printf '%s\n' "$arms")
for a in "${list[@]}"; do
  case "$a" in default|utility|background) ;; *) echo "replay-qos-sweep.sh: --arms takes default, utility, background" >&2; exit 2 ;; esac
done
mkdir -p "$dir"
status=0
files=()
i=0
for a in "${list[@]}"; do
  i=$((i + 1))
  f="$dir/$a-$i.json"
  echo "== arm $i/${#list[@]}: load-qos $a" >&2
  bash "$root/scripts/measure/replay-under-load.sh" --out "$f" --load-qos "$a" ${pass[@]+"${pass[@]}"} || status=1
  [ -s "$f" ] && files+=("$f")
done
python3 -I - "$dir/sweep.json" ${files[@]+"${files[@]}"} <<'PY'
import json, sys
out, files = sys.argv[1], sys.argv[2:]
arms = [json.load(open(f)) for f in files]
json.dump({"schema": "perf-vm-qos-sweep/v1", "arms": arms}, open(out, "w"), indent=1)
for r in arms:
    print(json.dumps({k: r.get(k) for k in ("load_qos", "frame_p95_ms", "renderer_main_busy_pct", "load_per_core", "cores", "host", "error")}))
PY
exit "$status"
