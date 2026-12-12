#!/usr/bin/env bash
set -euo pipefail

# Same-run before/after proof for #79028. BASE is the pre-change tree and HEAD is the tree under
# test. The same deterministic scenario runs on both sides while a CPU load is active.
#
#   cmux-ci test --setup bun -- bash webviews/bench/page-row-store-duress-ab.sh BASE HEAD

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root/webviews"
base=${1:?usage: page-row-store-duress-ab.sh BASE HEAD [rounds]}
head=${2:?usage: page-row-store-duress-ab.sh BASE HEAD [rounds]}
rounds=${3:-2}
out=${FAST_CHECKS_OUT:-$(mktemp -d)}
mkdir -p "$out"

depth=()
[[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
for sha in "$base" "$head"; do
  git -C "$root" cat-file -e "$sha^{commit}" 2>/dev/null || git -C "$root" fetch -q "${depth[@]}" https://github.com/manaflow-ai/cmux.git "$sha"
done

patch="$out/row-store-side.diff"
files=(
  webviews/src/agent-session/acpmux/direct.ts
  webviews/src/agent-session/acpmux/rows/chatSource.ts
  webviews/src/agent-session/acpmux/rows/host.ts
  webviews/src/agent-session/acpmux/rows/store.test.ts
  webviews/src/agent-session/acpmux/rows/store.ts
)
git -C "$root" diff "$base" "$head" -- "${files[@]}" >"$patch"
git -C "$root" apply --check "$patch"
restore() { git -C "$root" apply -R "$patch" 2>/dev/null || true; }
trap restore EXIT

load_pid=""
cleanup() {
  [[ -n "$load_pid" ]] && kill "$load_pid" 2>/dev/null || true
  [[ -n "$load_pid" ]] && wait "$load_pid" 2>/dev/null || true
}
trap cleanup EXIT
if command -v stress-ng >/dev/null 2>&1; then
  stress-ng --cpu "${DURESS_CPUS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}" --cpu-method matrixprod --timeout 900s --quiet &
  load_pid=$!
else
  (while :; do :; done) &
  load_pid=$!
fi

status=0
for round in $(seq 1 "$rounds"); do
  for side in before after; do
    [[ "$side" == after ]] && git -C "$root" apply "$patch"
    log="$out/page-row-store-$side-$round.log"
    echo "page-row-store-duress: round=$round side=$side"
    DURESS_ROWS="${DURESS_ROWS:-300}" DURESS_APPENDS="${DURESS_APPENDS:-24}" DURESS_PAGE_SIZE="${DURESS_PAGE_SIZE:-24}" \
      DURESS_SPIN_MS="${DURESS_SPIN_MS:-2}" bun bench/page-row-store-duress.bench.ts >"$log" 2>&1 || status=$?
    grep -E '"(mode|pageReplies|appendBatches|elapsedMs|pageReplyP95Ms|readAhead|pass)"' "$log" || tail -30 "$log"
    [[ "$side" == after ]] && git -C "$root" apply -R "$patch"
  done
done
exit "$status"
