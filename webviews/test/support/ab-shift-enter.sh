#!/usr/bin/env bash
# The Shift-Return load A/B (composer-shift-enter-load.test.ts): two commits, each a full `git archive`
# of its 40-character SHA, run at the same time on halves of one host's cores, so both sides see the
# same load. Both run the AFTER tree's load test and warm-up support, one harness. Prints each side's
# SHIFT-ENTER-STATS lines (median and p90 of dropped frames, worst gap, per engine and draft).
#
#   bash webviews/test/support/ab-shift-enter.sh BEFORE_SHA [AFTER_SHA (default HEAD)] [RUNS (default 9)]
set -uo pipefail
ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
BEFORE=$(git rev-parse --verify "${1:?BEFORE_SHA}^{commit}" 2>/dev/null || echo "$1")
AFTER=$(git rev-parse --verify "${2:-HEAD}^{commit}")
RUNS=${3:-9}
N=$(nproc)
H=$((N / 2))
W=$(mktemp -d)
for side in "before $BEFORE" "after $AFTER"; do
  set -- $side
  # A fleet worker's checkout has the source commit only and no `origin`: fetch the other by SHA.
  git cat-file -e "$2^{commit}" 2>/dev/null || git fetch -q origin "$2" 2>/dev/null ||
    git fetch -q --depth=1 https://github.com/manaflow-ai/cmux.git "$2" || exit 3
  mkdir -p "$W/$1"
  git archive "$2" | tar -x -C "$W/$1"
done
for file in test/composer-shift-enter-load.test.ts test/support/hostLoad.ts test/support/galleryFrame.ts test/support/warmDevServer.ts; do
  cp "$W/after/webviews/$file" "$W/before/webviews/$file"
done
for side in before after; do
  (cd "$W/$side/webviews" && (bun install --frozen-lockfile >/dev/null 2>&1 || bun install >/dev/null 2>&1)) &
done
wait
echo "before $BEFORE, after $AFTER, $RUNS runs; $N cores, load $(cut -d' ' -f1-3 /proc/loadavg)"
run() {
  (cd "$W/$1/webviews" && CMUX_BROWSER_TESTS=1 SHIFT_ENTER_RUNS=$RUNS taskset -c "$2" timeout 3000 \
    bun test test/composer-shift-enter-load.test.ts >"$W/$1.log" 2>&1)
  echo "$1 exit=$?" >>"$W/exits"
}
run before "0-$((H - 1))" &
run after "$H-$((N - 1))" &
wait
cat "$W/exits"
for side in before after; do
  echo "== $side"
  grep -E "SHIFT-ENTER-STATS|^\((pass|fail)\)|^error:|still cold" "$W/$side.log" | cut -c1-500
done
! grep -q "exit=[^0]" "$W/exits"
