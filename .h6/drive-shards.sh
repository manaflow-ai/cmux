#!/usr/bin/env bash
# h6 proof driver for the sharded CI guard group: run on the fleet in a checkout of the sharding PR's head.
#   drive-shards.sh shard N     the head workflow's "Run this shard of the ci guard group and the routed groups" step,
#                               GUARD_SHARD=N/4, as a push judged at its tip runs it; its guard-shard/ handoff saved
#   drive-shards.sh whole BASE  BASE's workflow step "Run the ci guard group and the routed groups" (the one unsharded
#                               job), at this same checkout, for the step verdicts side by side
#   drive-shards.sh verdict DIR the head's guard-shards-verdict.sh over DIR/guard-shard-1..4 (fetched from the scratch
#                               branch), and the join compared with DIR/whole.json step by step
set -uo pipefail
mode="$1"; arg="${2:-}"
O="${FAST_CHECKS_OUT:-/tmp/out}"; mkdir -p "$O"
HEAD_SHA=$(git rev-parse HEAD)
cg=$(awk -F: '$1 == "0" { print $3; exit }' /proc/self/cgroup 2>/dev/null)
leaf="/sys/fs/cgroup${cg%/}"
{ echo "mode $mode $arg head $HEAD_SHA"; echo "runner ${RUNNER_NAME:-?} host $(hostname)"
  echo "nproc $(getconf _NPROCESSORS_ONLN)"; echo "cgroup $cg memory.max=$(cat "$leaf/memory.max" 2>/dev/null) cpu.max=$(cat "$leaf/cpu.max" 2>/dev/null)"
  awk '/MemTotal|MemAvailable/' /proc/meminfo; } > "$O/env.txt"
cat "$O/env.txt"
( while :; do
    echo "$(date +%s) load=$(cut -d' ' -f1-3 /proc/loadavg) cpu.max=$(cat "$leaf/cpu.max" 2>/dev/null | tr ' ' /) mem.cur=$(cat "$leaf/memory.current" 2>/dev/null)"
    sleep 15
  done ) > "$O/samples.txt" 2>&1 &
sampler=$!
extract() {  # extract WORKFLOW STEP_NAME OUT: a step's run block, unindented
  awk -v name="- name: $2" 'index($0, name) {f=1} f && /^        run: \|/{r=1; next}
       r { if ($0 ~ /^          / || $0 ~ /^[[:space:]]*$/) { sub(/^          /, ""); print } else exit }' "$1" > "$3"
}
run_step() {  # run_step LABEL SCRIPT [ENV=VALUE...]
  local label="$1" script="$2"; shift 2
  export RUNNER_TEMP; RUNNER_TEMP=$(mktemp -d)
  export GUARD_JOB_STARTED; GUARD_JOB_STARTED=$(date +%s)
  export GUARDS_AT_TIP=true CMUX_GUARDS_BASE_SHA="" GITHUB_REPOSITORY=manaflow-ai/cmux
  local t0; t0=$(date +%s)
  env "$@" bash --noprofile --norc -eo pipefail "$script" > "$O/step-$label.log" 2>&1
  echo "step exit $? after $(( $(date +%s) - t0 ))s" >> "$O/step-$label.log"
  cp "$RUNNER_TEMP/guards-head.json" "$O/head-$label.json" 2>/dev/null
  cp "$RUNNER_TEMP/guards-head.json.failures.json" "$O/head-$label.failures.json" 2>/dev/null
  if [ -d "$RUNNER_TEMP/guard-shard" ]; then cp -R "$RUNNER_TEMP/guard-shard" "$O/$label"; fi
  /usr/bin/grep -a -E "cargo-mem-jobs:|cmux guards: |head pass cut|planned steps had no head|steps red|step exit" "$O/step-$label.log"
}
case "$mode" in
  shard)
    extract .github/workflows/cmux-next-guards.yml "Run this shard of the ci guard group and the routed groups" /tmp/step-shard.sh
    run_step "guard-shard-$arg" /tmp/step-shard.sh "GUARD_SHARD=$arg/4" ;;
  whole)
    git cat-file -e "$arg^{commit}" 2>/dev/null || git fetch -q --depth=1 origin "$arg"
    git show "$arg:.github/workflows/cmux-next-guards.yml" > /tmp/base-guards.yml
    extract /tmp/base-guards.yml "Run the ci guard group and the routed groups" /tmp/step-whole.sh
    run_step whole /tmp/step-whole.sh ;;
  verdict)
    in="$arg"
    t0=$(date +%s)
    bash scripts/ci/guard-shards-verdict.sh 4 "$in" "$O/verdict" scripts/ci > "$O/verdict.log" 2>&1
    echo "verdict exit $? after $(( $(date +%s) - t0 ))s" >> "$O/verdict.log"
    cat "$O/verdict.log" | tail -60
    python3 - "$O/verdict/guards-head.json" "$in/whole.json" "$O" <<'PY'
import json, sys
joined, whole, out = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), sys.argv[3]
def steps(d):
    return {k: v for k, v in d.items() if not k.startswith("_cmux_")}
j, w = steps(joined), steps(whole)
both = sorted(set(j) & set(w))
differ = [k for k in both if j[k] != w[k]]
lines = [f"joined: {len(j)} results, complete {joined.get('_cmux_complete')}; unsharded: {len(w)} results, complete {whole.get('_cmux_complete')}",
         f"in both: {len(both)}; verdicts differ: {len(differ)}",
         f"only in the join: {len(set(j) - set(w))}; only unsharded: {len(set(w) - set(j))}"]
lines += [f"DIFFER {k}: joined {j[k]} unsharded {w[k]}" for k in differ]
lines += [f"ONLY-UNSHARDED {k}" for k in sorted(set(w) - set(j))]
open(f"{out}/compare.txt", "w").write("\n".join(lines) + "\n")
print("\n".join(lines[:60]))
PY
    ;;
esac
kill "$sampler" 2>/dev/null
head -2 "$O/samples.txt"; tail -2 "$O/samples.txt"
