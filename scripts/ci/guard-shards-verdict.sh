#!/usr/bin/env bash
# The cmux-next CI guard group's verdict over its shards (cmux-next-guards.yml ci-guard-verdict).
#
#   scripts/ci/guard-shards-verdict.sh K SHARDS OUT SCRIPTS
#
# SHARDS holds guard-shard-1 .. guard-shard-K, each one shard job's upload: guards-head.json (run_ci_guards.py
# --results, with its .failures.json), guards-base.json when the shard had a base checkout, and `tip` (true when the
# push is judged at its tip). The heads are joined into OUT/guards-head.json and the bases into OUT/guards-base.json
# (run_ci_guards.py --merge-shards), then judged by guards_new_reds.py as the one job judged its own results. SCRIPTS
# is the scripts/ci folder to run them from.
#
# A shard cut short, or one that left no results, leaves the join incomplete. The verdict is then red and prints no
# closing line (`cmux guards: N steps passed, M failed`), so the merge gate (base_red_excuse.py GUARD_RUN_DONE)
# never reads a cut-short group as a verdict.
set -uo pipefail
if [ "$#" -ne 4 ]; then
  echo "usage: $0 K SHARDS OUT SCRIPTS" >&2
  exit 2
fi
count="$1" shards="$2" out="$3" scripts="$4"
heads=() bases=() based=0 tip=""
for i in $(seq 1 "$count"); do
  dir="$shards/guard-shard-$i"
  heads+=("$dir/guards-head.json")
  bases+=("$dir/guards-base.json")
  if [ -f "$dir/guards-base.json" ]; then based=1; fi
  if [ -s "$dir/tip" ]; then tip="$(cat "$dir/tip")"; fi
done
mkdir -p "$out"
# Each shard re-ran its own head reds on the base, or reused their recorded verdicts. A shard with a base checkout
# that left no base results leaves the base incomplete, so its reds read as unknown, never as the change's.
if [ "$based" = 1 ]; then
  python3 "$scripts/run_ci_guards.py" --merge-shards "$count" "$out/guards-base.json" "${bases[@]}" || true
fi
whole=0
python3 "$scripts/run_ci_guards.py" --merge-shards --closing-line "$count" "$out/guards-head.json" "${heads[@]}" && whole=1
status=0
if [ "$tip" = true ]; then
  python3 "$scripts/guards_new_reds.py" --tip "$out/guards-head.json" || status=$?
else
  python3 "$scripts/guards_new_reds.py" "$out/guards-head.json" "$out/guards-base.json" || status=$?
fi
if [ "$whole" != 1 ]; then
  echo "::error title=ci guard group incomplete::a shard was cut short or left no results; its unfinished steps have no verdict"
  exit 1
fi
exit "$status"
