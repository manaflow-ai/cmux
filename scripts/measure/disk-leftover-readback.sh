#!/usr/bin/env bash
# Read-only census of the disk a fleet Mac's eviction cannot finish: the aside trees glaeda-disk renamed for deletion
# and never removed (.glaeda-disk-deleting-*), the perf bench's rival app copies (rivals-copies), and the cmux-disk
# pass that holds evict.lock now. 2026-11-29: cmux8s sat at 10 GiB free while one pass blocked 38 min in chmod() on a
# read-only Claude.app copy there (teamleaderleo/glaeda#3276); the hosts an operator could not ssh into ran this as a
# light fleet step instead. It deletes and changes nothing. One line per home, then one summary line:
#   home=PATH aside_trees=N aside_gib=N aside_app_trees=N rivals_copies=N rivals_gib=N evict_pass_min=N|none unreadable=0|1
#   host=NAME free_gib=N aside_trees=N aside_gib=N rivals_copies=N rivals_gib=N
# Usage (any directory, on a fleet Mac): scripts/measure/disk-leftover-readback.sh [HOME...]
set -o pipefail  # not -u: macOS /bin/bash 3.2 calls an empty "${a[@]}" unbound (cmux25..33, 2026-11-29)
shopt -s nullglob
kib() { du -sk "$@" 2>/dev/null | awk '{s += $1} END {print s + 0}'; }
gib() { awk -v k="$1" 'BEGIN {printf "%.1f", k / 1048576}'; }
homes=("$@")
[ ${#homes[@]} -gt 0 ] || homes=(/Users/*)
tot_n=0 tot_k=0 tot_r=0 tot_rk=0
for home in "${homes[@]}"; do
  [ -d "$home" ] || continue
  case "$home" in */Shared|*/Guest) continue ;; esac
  unreadable=0
  [ -r "$home/Library/Caches" ] && [ -x "$home/Library/Caches" ] || unreadable=1
  asides=("$home"/Library/Caches/*/.glaeda-disk-deleting-* "$home"/Library/Caches/*/*/.glaeda-disk-deleting-* \
          "$home"/.cache/*/.glaeda-disk-deleting-*)
  apps=0
  for a in "${asides[@]}"; do
    [ -n "$(find "$a" -maxdepth 3 -name '*.app' -print -quit 2>/dev/null)" ] && apps=$((apps + 1))
  done
  rivals=("$home"/Library/Caches/cmux-perf-bench/rivals-copies/*)
  k=0; [ ${#asides[@]} -gt 0 ] && k=$(kib "${asides[@]}")
  rk=0; [ ${#rivals[@]} -gt 0 ] && rk=$(kib "${rivals[@]}")
  pass=none
  owner="$home/.cache/glaeda-disk/evict.owner.json"
  if [ -r "$owner" ]; then
    pass=$(python3 - "$owner" <<'PY'
import json, os, sys, time
try:
    d = json.load(open(sys.argv[1]))
    os.kill(int(d["pid"]), 0)
    print(int((time.time() - float(d["started_at"])) / 60))
except PermissionError:
    print(int((time.time() - float(d["started_at"])) / 60))
except Exception:
    print("none")
PY
)
  fi
  [ ${#asides[@]} -eq 0 ] && [ ${#rivals[@]} -eq 0 ] && [ "$pass" = none ] && [ "$unreadable" = 0 ] && continue
  echo "home=$home aside_trees=${#asides[@]} aside_gib=$(gib "$k") aside_app_trees=$apps rivals_copies=${#rivals[@]}" \
    "rivals_gib=$(gib "$rk") evict_pass_min=$pass unreadable=$unreadable"
  tot_n=$((tot_n + ${#asides[@]})) tot_k=$((tot_k + k)) tot_r=$((tot_r + ${#rivals[@]})) tot_rk=$((tot_rk + rk))
done
free=$(df -k /System/Volumes/Data 2>/dev/null | awk 'NR == 2 {printf "%.0f", $4 / 1048576}')
echo "host=$(scutil --get LocalHostName 2>/dev/null || hostname -s) free_gib=${free:-?} aside_trees=$tot_n" \
  "aside_gib=$(gib "$tot_k") rivals_copies=$tot_r rivals_gib=$(gib "$tot_rk")"
