#!/usr/bin/env bash
# h6 proof driver for the ci guard group's head bound: run on the fleet in a checkout of the fix's head.
# 1. The step's own worker line for each slot shape (getconf and the memory figures faked).
# 2. The real "Run the ci guard group and the routed groups" step, as a push judged at its tip runs it, at the head.
# 3. The same step of the base's workflow, the checkout moved to the base, for the red lists side by side.
set -uo pipefail
BASE="$1"
O="${FAST_CHECKS_OUT:-/tmp/out}"; mkdir -p "$O"
HEAD_SHA=$(git rev-parse HEAD)
cg=$(awk -F: '$1 == "0" { print $3; exit }' /proc/self/cgroup 2>/dev/null)
limits() {  # every cgroup on this process's path, leaf first: memory.max and cpu.max
  local p="/sys/fs/cgroup${cg%/}"
  while :; do
    echo "  $p memory.max=$(cat "$p/memory.max" 2>/dev/null) cpu.max=$(cat "$p/cpu.max" 2>/dev/null)"
    [ "$p" = /sys/fs/cgroup ] && break; p="${p%/*}"; [ -n "$p" ] || break
  done
}
{ echo "head $HEAD_SHA base $BASE"; echo "runner ${RUNNER_NAME:-?} host $(hostname)"
  echo "nproc $(getconf _NPROCESSORS_ONLN) os.cpu_count $(python3 -c 'import os; print(os.cpu_count())')"
  echo "cgroup $cg"; limits; awk '/MemTotal|MemAvailable/' /proc/meminfo; } > "$O/env.txt"
cat "$O/env.txt"
# Every 15 s while it runs: the leaf's cpu.max and memory, the load, the memory left.
( leaf="/sys/fs/cgroup${cg%/}"
  while :; do
    echo "$(date +%s) load=$(cut -d' ' -f1-3 /proc/loadavg) cpu.max=$(cat "$leaf/cpu.max" 2>/dev/null | tr ' ' /)" \
         "mem.max=$(cat "$leaf/memory.max" 2>/dev/null) mem.cur=$(cat "$leaf/memory.current" 2>/dev/null)" \
         "avail_kB=$(awk '/MemAvailable/{print $2}' /proc/meminfo) pressure=$(head -1 "$leaf/memory.pressure" 2>/dev/null | tr ' ' ,)"
    sleep 15
  done ) > "$O/samples.txt" 2>&1 &
sampler=$!

extract() {  # extract WORKFLOW OUT: the guard group's run step (its block, unindented)
  awk '/- name: Run the ci guard group and the routed groups/{f=1} f && /^        run: \|/{r=1; next}
       r { if ($0 ~ /^          / || $0 ~ /^[[:space:]]*$/) { sub(/^          /, ""); print } else exit }' "$1" > "$2"
}
# The base commit, for the base script and the base pass (a depth-1 checkout has only the head).
git cat-file -e "$BASE^{commit}" 2>/dev/null || git fetch -q --depth=1 origin "$BASE" 2>>"$O/env.txt" || echo "base fetch failed" >> "$O/env.txt"
extract .github/workflows/cmux-next-guards.yml /tmp/step-head.sh
sed -n '/^workers=\$(env -u CARGO_BUILD_JOBS/,/|| workers=/p' /tmp/step-head.sh > /tmp/workers.sh
{ echo "the step's worker line:"; cat /tmp/workers.sh; echo; } > "$O/sizing.txt"
# threads, memory.max GiB (0: none), MemTotal GiB, cpu.max (quota/period on the slot, "-": none; "P": the parent carries 400000 100000)
for shape in "96 8 384 800000/100000" "96 8 384 400000/100000" "96 24 384 -" "96 24 384 250000/100000" "96 64 384 P" "96 8 384 max/100000" "8 14 64 -" "8 0 32 -" "4 0 16 -" "96 8 384 garbage"; do
  set -- $shape
  d=$(mktemp -d)
  printf '#!/bin/sh\necho %s\n' "$1" > "$d/getconf"; chmod +x "$d/getconf"
  mkdir -p "$d/cg/slot"
  if [ "$2" != 0 ]; then echo $(( $2 * 1073741824 )) > "$d/cg/slot/memory.max"; fi
  case "$4" in -) ;; P) echo "400000 100000" > "$d/cg/cpu.max" ;; *) echo "$4" | tr / " " > "$d/cg/slot/cpu.max" ;; esac
  echo "0::/slot" > "$d/proc_cgroup"
  echo "MemTotal: $(( $3 * 1048576 )) kB" > "$d/meminfo"
  w=$(PATH="$d:$PATH" CARGO_GROUPS_CGROUP_ROOT="$d/cg" CARGO_GROUPS_PROC_CGROUP="$d/proc_cgroup" \
      CARGO_GROUPS_MEMINFO="$d/meminfo" bash -c "$(cat /tmp/workers.sh)"$'\necho "$workers"' 2>>"$O/sizing.txt")
  echo "slot: $1 threads, memory.max ${2}G (0: none), MemTotal ${3}G, cpu.max $4 -> workers $w (before this change: $1)" >> "$O/sizing.txt"
  # A cargo caller passes no --cpu-quota: its count is the base script's, whatever cpu.max says.
  for args in "" "--gib-per-job 6 --max 4" "--gib-per-job 16 --max 8"; do
    for which in base head; do
      s=scripts/ci/cargo-mem-jobs.sh; [ $which = base ] && { git show "$BASE:$s" > /tmp/mj-base.sh 2>/dev/null; s=/tmp/mj-base.sh; }
      out=$(PATH="$d:$PATH" CARGO_GROUPS_CGROUP_ROOT="$d/cg" CARGO_GROUPS_PROC_CGROUP="$d/proc_cgroup" \
          CARGO_GROUPS_MEMINFO="$d/meminfo" env -u CARGO_BUILD_JOBS bash "$s" $args 2>/dev/null; echo "exit $?")
      eval "out_$which=\"\$out\""
    done
    [ "$out_base" = "$out_head" ] && v=same || v=DIFFERENT
    echo "  cargo caller [$args]: base $(echo $out_base) head $(echo $out_head) $v" >> "$O/sizing.txt"
  done
done
cat "$O/sizing.txt"

run_step() {  # run_step LABEL DIR SCRIPT
  local label="$1" dir="$2" script="$3" t0
  export RUNNER_TEMP; RUNNER_TEMP=$(mktemp -d)
  export GUARD_JOB_STARTED; GUARD_JOB_STARTED=$(date +%s)
  export GUARDS_AT_TIP=true CMUX_GUARDS_BASE_SHA="" GITHUB_REPOSITORY=manaflow-ai/cmux
  t0=$(date +%s)
  (cd "$dir" && bash --noprofile --norc -eo pipefail "$script") > "$O/step-$label.log" 2>&1
  echo "step exit $? after $(( $(date +%s) - t0 ))s" >> "$O/step-$label.log"
  cp "$RUNNER_TEMP/guards-head.json" "$O/head-$label.json" 2>/dev/null
  cp "$RUNNER_TEMP/guards-head.json.failures.json" "$O/head-$label.failures.json" 2>/dev/null
  echo "== $label"
  grep -a -E "cargo-mem-jobs:|cmux guards: [0-9]+ groups|cmux guards: [0-9]+ steps passed|head pass cut|planned steps had no head|step exit" "$O/step-$label.log"
}
run_step head "$PWD" /tmp/step-head.sh

if git cat-file -e "$BASE^{commit}" 2>/dev/null || git fetch -q --depth=1 origin "$BASE" 2>>"$O/env.txt"; then
  # The same checkout at the base: the same remotes, depth and caches as the head's pass.
  git checkout -q -f --detach "$BASE" && extract .github/workflows/cmux-next-guards.yml /tmp/step-base.sh \
    && run_step base "$PWD" /tmp/step-base.sh
  git checkout -q -f --detach "$HEAD_SHA"
else
  echo "base $BASE not fetchable; no base pass" | tee -a "$O/env.txt"
fi
python3 - "$O" <<'PY'
import json, sys, os
o = sys.argv[1]
def reds(p):
    try:
        d = json.load(open(p))
    except OSError:
        return None
    return {k for k, v in d.items() if v is False and " :: " not in k}
h, b = reds(f"{o}/head-head.json"), reds(f"{o}/head-base.json")
print("head reds", None if h is None else len(h), "base reds", None if b is None else len(b))
if h is not None and b is not None:
    print("red at head only:", sorted(h - b))
    print("red at base only:", sorted(b - h))
PY
kill "$sampler" 2>/dev/null
cat "$O/samples.txt" | head -3; tail -3 "$O/samples.txt"
