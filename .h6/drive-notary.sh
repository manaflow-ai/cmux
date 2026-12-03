#!/usr/bin/env bash
# h6 proof driver for the release-notary guards' worker count, run on a cmux-linux slot in a checkout of the head.
# Each pass runs the release-notary group as the job does (--deadline 780), inside a transient systemd scope with a
# real memory.max, as an elastic slot's. getconf answers 96 for the worker line only (an elastic slot's visible
# threads); the steps see the slot's own. Passes:
#   base-2G: --jobs 96 (the base step's one worker per visible thread) under 2 GiB
#   head-2G: the head step's worker line, run inside the 2 GiB scope
#   head-8G: the same under 8 GiB
#   base-8G: --jobs 96 under 8 GiB
set -uo pipefail
O="${FAST_CHECKS_OUT:-/tmp/out}"; mkdir -p "$O"
REPO=$PWD
{ echo "head $(git rev-parse HEAD) runner ${RUNNER_NAME:-?} nproc $(getconf _NPROCESSORS_ONLN)"
  awk '/MemTotal|MemAvailable/' /proc/meminfo; cat /proc/self/cgroup; } > "$O/env.txt"

awk '/- name: Run the release-notary guards/{f=1} f && /^        run: \|/{r=1; next}
     r { if ($0 ~ /^          / || $0 ~ /^[[:space:]]*$/) { sub(/^          /, ""); print } else exit }' \
  .github/workflows/cmux-next-guards.yml > /tmp/notary-step.sh
sed -n '/^workers=\$(env -u CARGO_BUILD_JOBS/,/|| workers=/p' /tmp/notary-step.sh > /tmp/notary-workers.sh
{ echo "the step's worker line:"; cat /tmp/notary-workers.sh; } >> "$O/env.txt"
mkdir -p /tmp/fake96; printf '#!/bin/sh\necho 96\n' > /tmp/fake96/getconf; chmod +x /tmp/fake96/getconf

cat > /tmp/notary-pass.sh <<'EOF'
#!/usr/bin/env bash
# notary-pass.sh LABEL MODE: runs inside the scope.
label=$1 mode=$2
cd "$REPO" || exit 3
cg=$(awk -F: '$1 == "0" { print $3; exit }' /proc/self/cgroup)
echo "$label: cgroup $cg memory.max $(cat /sys/fs/cgroup$cg/memory.max 2>/dev/null) cpu.max $(cat /sys/fs/cgroup$cg/cpu.max 2>/dev/null)"
if [ "$mode" = base ]; then
  workers=96
else
  workers=$(PATH="/tmp/fake96:$PATH" bash -c "$(cat /tmp/notary-workers.sh)"$'\necho "$workers"')
fi
echo "$label: workers $workers"
t0=$(date +%s)
scripts/ci/guards-local.sh --no-stamp --keep-going --jobs "$workers" --group release-notary --deadline 780 \
  --results "$O/$label.json" > "$O/$label.log" 2>&1
st=$?
echo "$label: exit $st after $(( $(date +%s) - t0 ))s; peak $(( $(cat /sys/fs/cgroup$cg/memory.peak 2>/dev/null || echo 0) / 1048576 )) MiB;" \
     "events $(tr '\n' ' ' < /sys/fs/cgroup$cg/memory.events 2>/dev/null)"
grep -a -E "cmux guards: [0-9]+ (groups|steps passed)|timed out|deadline|still running" "$O/$label.log" | head -6
EOF
chmod +x /tmp/notary-pass.sh

capped() {  # capped LABEL MODE MEM
  if sudo -n true 2>/dev/null && command -v systemd-run >/dev/null; then
    sudo -n systemd-run --scope --quiet -p MemoryMax="$3" -p MemorySwapMax=0 --uid="$(id -u)" --gid="$(id -g)" -- \
      env HOME="$HOME" PATH="$PATH" REPO="$REPO" O="$O" USER="$USER" /tmp/notary-pass.sh "$1" "$2"
  else
    echo "$1: no sudo systemd-run here; uncapped"
    REPO="$REPO" O="$O" /tmp/notary-pass.sh "$1" "$2"
  fi
}
git submodule status ghostty-next >/dev/null 2>&1 || true
for pass in "base-2G base 2G" "head-2G head 2G" "head-8G head 8G" "base-8G base 8G"; do
  set -- $pass
  capped "$1" "$2" "$3" 2>&1 | tee -a "$O/summary.txt"
done
python3 - "$O" <<'PY'
import json, sys
o = sys.argv[1]
for label in ("base-2G", "head-2G", "head-8G", "base-8G"):
    try:
        d = json.load(open(f"{o}/{label}.json"))
    except OSError:
        print(label, "no results"); continue
    steps = {k: v for k, v in d.items() if not k.startswith("_") and " :: " not in k}
    print(label, "judged", len(steps), "red", sum(1 for v in steps.values() if v is False),
          "complete", d.get("_cmux_complete"))
PY
