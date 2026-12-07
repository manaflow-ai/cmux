#!/usr/bin/env bash
# wait-dev-daily-tree.sh: a cmux NEXT DEV daily run builds exactly the SHA the
# dispatcher asked for, so it cannot hand a cold cmux-tui tree to a later
# same-tree run: that run starts only while the branch tip is still this SHA
# (scripts/ci/cmux_next_tree_notify.py is_current), and feat-cmux-next moves
# every few minutes. From 01:59Z on 2026-10-14 every DEV daily run deferred and
# published nothing (source run 38549784378 at 55e171d0: routing jobs only).
# The run now waits for its own tree and builds it. No network: the probe is a stub.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SCRIPT="$ROOT/scripts/cmux-next/wait-dev-daily-tree.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { printf '%s\n' "$@" >&2; exit 1; }

# The stub probe answers from a queue: one state per call.
cat > "$TMP/probe" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == probe ]] || exit 9
[[ "${CMUX_TUI_TREE_RECHECK_SECONDS:-}" == 0 && "${CMUX_TUI_TREE_PUBLISHER_WAIT_SECONDS:-}" == 0 ]] || { echo "the waiter must not wait inside the probe" >&2; exit 9; }
echo "${CMUX_TUI_TREE_DISPATCH:-unset}" >> "$QUEUE.dispatch"
n=$(cat "$QUEUE.n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$QUEUE.n"
state=$(sed -n "${n}p" "$QUEUE"); state=${state:-deferred}
reason="stub $state"
# nopub: the probe read every artifacts run and none builds this tree.
[[ "$state" != nopub ]] || { state=failed; reason="no cmux-tui artifacts run can publish tree abc. push hint"; }
{ echo "tree_state=$state"; echo "tree_key=abc"; echo "tree_fetch_key="; echo "tree_reason=$reason"; } >> "$GITHUB_OUTPUT"
STUB
chmod +x "$TMP/probe"
# The stub older-tree: none unless OLDER names a tree; counts its calls.
cat > "$TMP/older" <<'STUB'
#!/usr/bin/env bash
echo x >> "$QUEUE.older"
[[ -n "${OLDER:-}" ]] || { echo "older-tree: none" >&2; exit 1; }
printf 'commit=%s\nkey=%s\nsource_commit=%s\ntip_key=%s\nbehind=0\nbehind_hours=0\ntree_from=%s 160 1\n' \
  "$(printf 'c%.0s' {1..40})" "$OLDER" "$(printf 'd%.0s' {1..40})" "$(printf 'e%.0s' {1..40})" "$(printf 'f%.0s' {1..40})"
STUB
chmod +x "$TMP/older"

run() { # <states...>
  printf '%s\n' "$@" > "$TMP/queue"; rm -f "$TMP/queue.n" "$TMP/queue.dispatch" "$TMP/queue.older"; : > "$TMP/out"
  status=0
  out=$(CMUX_TUI_TREE_DISPATCH=1 QUEUE="$TMP/queue" GITHUB_OUTPUT="$TMP/out" CMUX_DEV_TREE_PROBE="$TMP/probe" CMUX_DEV_TREE_OLDER="$TMP/older" \
    CMUX_DEV_TREE_OLDER_EVERY_SECONDS="${OLDER_EVERY:-600}" \
    CMUX_DEV_TREE_NO_PUBLISHER_SECONDS="${NOPUB_HOLD:-300}" \
    CMUX_DEV_TREE_POLL_SECONDS="${POLL:-0}" CMUX_DEV_TREE_WAIT_SECONDS="${WAIT:-60}" bash "$SCRIPT" 2>&1) || status=$?
}
[[ -f "$SCRIPT" ]] || fail "missing $SCRIPT"

# Deferred twice, then published: ready, after three looks.
run deferred deferred ready
[[ "$status" == 0 ]] || fail "a tree that publishes while waiting must succeed (exit $status):" "$out"
grep -qx "tree_state=ready" "$TMP/out" || fail "the job output must say ready:" "$(cat "$TMP/out")"
[[ "$(cat "$TMP/queue.n")" == 3 ]] || fail "expected 3 probes, got $(cat "$TMP/queue.n")"
[[ "$(grep -c '^tree_state=' "$TMP/out")" == 1 ]] || fail "only the final probe's outputs are kept:" "$(cat "$TMP/out")"

# A probe that just re-dispatched the publisher says failed until GitHub
# lists the new run: a failed answer is looked at again before giving up.
run failed ready
[[ "$status" == 0 ]] && grep -qx "tree_state=ready" "$TMP/out" || fail "a failed answer followed by ready must succeed (exit $status):" "$out"

# The probe can say failed while a same-tree artifacts run is still active
# (DEV run 38562080086 gave up at 12:25Z while run 38561677744 was publishing
# its tree). Failed answers are polled like deferred ones until the deadline.
run failed failed failed failed ready
[[ "$status" == 0 ]] && grep -qx "tree_state=ready" "$TMP/out" || fail "repeated failed answers followed by ready must succeed (exit $status):" "$out"
[[ "$(cat "$TMP/queue.n")" == 5 ]] || fail "expected 5 probes, got $(cat "$TMP/queue.n")"
# Each probe may re-dispatch a heavy artifacts run: only the probes up to the
# first failed answer may, so a tree whose build keeps failing is not rebuilt
# for the whole wait.
[[ "$(tr '\n' ' ' < "$TMP/queue.dispatch")" == "1 0 0 0 0 " ]] || fail "dispatch must stop after the first failed answer: $(tr '\n' ' ' < "$TMP/queue.dispatch")"

# Nothing published it by the deadline: fail visibly with the last state.
WAIT=0 run failed failed
[[ "$status" != 0 ]] || fail "a failed tree must fail the wait at the deadline:" "$out"
grep -qx "tree_state=failed" "$TMP/out" || fail "the output must carry the failed state:" "$(cat "$TMP/out")"
grep -q "still not published" < <(printf '%s\n' "$out") || fail "the deadline must give a reason:" "$out"

# Still deferred at the deadline: fail, saying so.
WAIT=0 run deferred deferred deferred
[[ "$status" != 0 ]] && grep -q "still not published" < <(printf '%s\n' "$out") || fail "a deadline must fail with a reason (exit $status):" "$out"

# Own tree ready on the first look: the older-tree search never runs.
run ready
[[ "$status" == 0 && ! -e "$TMP/queue.older" ]] || fail "a ready tree must not search older trees (exit $status):" "$out"

# Path routing said skipped (its 50-commit fallback found nothing) and the own
# tree stays cold: the nightly's older published tree is taken on the first
# look (run 45955325112, 2026-11-27: every compile skipped, no DEV publish).
key=$(printf 'a%.0s' {1..40})
OLDER=$key run failed failed failed
[[ "$status" == 0 ]] || fail "an older published tree must let the DEV app build (exit $status):" "$out"
grep -qx "tree_state=ready" "$TMP/out" && grep -qx "tree_fetch_key=$key" "$TMP/out" \
  || fail "the output must say ready and fetch the older tree:" "$(cat "$TMP/out")"
grep -qx "tree_key=$(printf 'e%.0s' {1..40})" "$TMP/out" || fail "tree_key stays this commit's own tree:" "$(cat "$TMP/out")"
[[ "$(grep -c '^tree_state=' "$TMP/out")" == 1 ]] || fail "one tree_state only:" "$(cat "$TMP/out")"
[[ "$(cat "$TMP/queue.n")" == 1 ]] || fail "the older tree is taken on the first look, got $(cat "$TMP/queue.n") probes"

# No older tree on the first look: keep waiting, ask again each interval.
OLDER_EVERY=0 run deferred deferred ready
[[ "$status" == 0 && "$(wc -l < "$TMP/queue.older")" == 2 ]] || fail "older-tree must be asked each interval (exit $status, $(wc -l < "$TMP/queue.older" 2>/dev/null) asks):" "$out"
OLDER_EVERY=600 run deferred deferred ready
[[ "$(wc -l < "$TMP/queue.older")" == 1 ]] || fail "older-tree is asked once per interval, got $(wc -l < "$TMP/queue.older")"

# The probe proves no artifacts run builds this tree (this job cannot start
# one): the wait stops after the hold, not at the 3300s deadline. From 23:16Z on
# 2026-11-27 every DEV daily run held a runner 57 min for such a tree
# (run 46086091622: "has no publisher").
NOPUB_HOLD=1 POLL=1 WAIT=600 run nopub nopub nopub nopub nopub nopub nopub nopub
[[ "$status" != 0 ]] || fail "a tree no publisher builds must fail the wait (exit $status):" "$out"
grep -q "no cmux-tui artifacts run has been building this tree" < <(printf '%s\n' "$out") || fail "the early stop must say why:" "$out"
grep -qx "tree_state=failed" "$TMP/out" || fail "the output must carry the failed state:" "$(cat "$TMP/out")"
(( $(cat "$TMP/queue.n") < 8 )) || fail "the wait must stop at the hold, got $(cat "$TMP/queue.n") probes"
# A publisher that appears within the hold still wins.
NOPUB_HOLD=60 run nopub nopub ready
[[ "$status" == 0 ]] && grep -qx "tree_state=ready" "$TMP/out" || fail "a tree published within the hold must succeed (exit $status):" "$out"
# Any other answer restarts the hold: deferred between no-publisher answers. A 1s hold tripped whenever one
# loop crossed a SECONDS tick (a loaded runner, PR #75403); 3s still trips across the 4+ polls an unreset hold
# would count by the third nopub.
NOPUB_HOLD=3 POLL=1 WAIT=600 run nopub deferred nopub deferred nopub deferred ready
[[ "$status" == 0 ]] || fail "a deferred answer must restart the no-publisher hold (exit $status):" "$out"
# The hold at 0 keeps the full wait.
NOPUB_HOLD=0 WAIT=0 run nopub
[[ "$status" != 0 ]] && grep -q "still not published" < <(printf '%s\n' "$out") || fail "hold 0 must keep the deadline stop (exit $status):" "$out"

echo "PASS: a DEV daily run waits for its own cmux-tui tree, or builds against the nightly's older published tree"
