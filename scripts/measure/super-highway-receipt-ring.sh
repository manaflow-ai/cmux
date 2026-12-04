#!/usr/bin/env bash
# Before/after on one machine: the ring move bench at base d791e3d8 (flush_session
# receipt; or $1) and at this checkout's HEAD (journal-durable receipt). cmux#67253.
set -uo pipefail
ROOT=$(git rev-parse --show-toplevel)
source "$ROOT/scripts/measure/fetch-commit.sh"
BASE=${1:-d791e3d82b912327ad85091cbe24aa861d8a03bb}  # pass the merge's parent: --arg SHA
measure_fetch_commit "$ROOT" "$BASE" || exit 1
BASE_TMP=$(mktemp -d)
BASE_TREE=$BASE_TMP/base
# rm first, then prune drops the worktree record git keeps for it.
cleanup() { rm -rf "$BASE_TMP"; git -C "${ROOT:-.}" worktree prune 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git -C "$ROOT" worktree add -q --detach "$BASE_TREE" "$BASE" || exit 1
git -C "$BASE_TREE" submodule update --init --depth 1 ghostty 2>/dev/null || true
export CARGO_TARGET_DIR="$ROOT/cmux-tui/target"
bench() {
  (cd "$1/cmux-tui" && RING_LAPS=8 RING_TURNS=20 cargo test -q -p acpmux --features hub-carrier \
    --test hub_carrier a_chat_round_the_ring_imports_in_flat_time -- --nocapture 2>&1) \
    | grep -E 'drove|RING|test result|panicked|error' | sed "s/^/$2: /"
}
bench "$BASE_TREE" base
bench "$ROOT" head
