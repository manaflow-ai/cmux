#!/usr/bin/env bash
# Cloud checkout timing: how soon a chat can read files when the checkout downloads in the
# background (cmux-tui-core git_seed `play_while_filling`), against today's whole checkout.
# Leo (ask-ef35ebdc1d): "play partially as it downloads in the background".
#   scripts/measure/cloud-partial-hydrate.sh full|play|kill|worktree     (one JSON line per step)
# full: blobless clone, then the whole checkout (every tool waits for it today).
# play: clone, head (head_patterns), hot files (what HEAD's last 50 commits changed), then
#   WORK's missing blobs fetched in chunks in the background while one want (docs/cloud/)
#   is served by its own reapply, then the whole tree from local objects.
# kill: as play, the download SIGKILLed after KILL_AFTER s (default 15), then started again:
#   it fetches only what is still missing.
# worktree (RFD 0206, "worktree creation is a signal"): an agent's `git worktree add` of WT_REF
#   (default HEAD~400) in the seeded clone, made while the seed is at its head (wt_mid_fill: does
#   the new checkout inherit the head-only sparse patterns?), once the clone is whole (wt_whole:
#   its blob fetches, one batch or one per file), and head first (wt_head, then wt_rest).
#   Each wt step's "files" is the new worktree's checked-out files of its "tree" files, and
#   "fetches" the git fetch children it started.
# Network-bound, against GitHub (URL, REF); run it on the machine you want numbers for.
set -euo pipefail
MODE=${1:?mode}
REF=${REF:-feat-cmux-next}
URL=${URL:-https://github.com/manaflow-ai/cmux}
CHUNK=${CHUNK:-4000}
ROOT=${ROOT:-${TMPDIR:-/tmp}/cloud-partial-hydrate}
mkdir -p "$ROOT"
DIR="$ROOT/$MODE-$(date +%s)"
export GIT_TERMINAL_PROMPT=0
now() { date +%s.%N; }
T0=$(now)
step() {
  local end; end=$(now)
  printf '{"mode":"%s","step":"%s","s":%.3f,"since_start_s":%.3f,"objects_bytes":%s,"files":%s,"missing":%s}\n' \
    "$MODE" "$1" "$(echo "$end - $2" | bc)" "$(echo "$end - $T0" | bc)" \
    "$(( $(du -sk "$DIR/.git/objects" | cut -f1) * 1024 ))" \
    "$(git -C "$DIR" ls-files -t 2>/dev/null | grep -c '^H ' || true)" "$(missing | wc -l)"
}
missing() {
  git -C "$DIR" ls-tree -r --format='%(objecttype) %(objectname)' HEAD | awk '$1=="blob"{print $2}' |
    GIT_NO_LAZY_FETCH=1 git -C "$DIR" cat-file --batch-check='%(objectname)' 2>/dev/null | awk '$2=="missing"{print $1}'
}
fetch_rest() {
  local list; list=$(mktemp)
  missing > "$list"
  split -l "$CHUNK" "$list" "$list."
  for c in "$list".*; do
    git -C "$DIR" -c fetch.negotiationAlgorithm=noop fetch --no-recurse-submodules -q origin --no-tags --no-write-fetch-head \
      --recurse-submodules=no --filter=blob:none --stdin < "$c"
  done
  rm -f "$list" "$list".*
}
s=$(now)
git clone -q --filter=blob:none --no-checkout --single-branch --branch "$REF" -- "$URL" "$DIR"
step clone "$s"
cd "$DIR"
if [ "$MODE" = full ]; then
  s=$(now); git checkout -q --force --detach HEAD --; step checkout_whole "$s"; exit 0
fi
HEAD_SHA=$(git rev-parse HEAD)
git config core.sparseCheckout true
git config core.sparseCheckoutCone false
mkdir -p .git/info
pat() { printf '%s' "$1" > .git/info/sparse-checkout; }
P=$'/*\n!/*/\n'
for d in .agents .claude .codex .cursor .gemini .github .vscode .devcontainer; do P+="/$d/"$'\n'"/$d/**"$'\n'; done
pat "$P"
s=$(now); git checkout -q --force --detach "$HEAD_SHA" --; step head "$s"
while read -r f; do [ -n "$f" ] && P+="/$f"$'\n'; done < <(git log -n 50 --name-only --format= "$HEAD_SHA" | grep -v '^$' | sort -u)
pat "$P"
s=$(now); git sparse-checkout reapply; step hot "$s"

wt() { # wt STEP START DIR: one JSON line for a new worktree
  local end; end=$(now)
  printf '{"mode":"%s","step":"%s","s":%.3f,"files":%s,"tree":%s,"fetches":%s}\n' "$MODE" "$1" \
    "$(echo "$end - $2" | bc)" "$(git -C "$3" ls-files -t | grep -c '^H ' || true)" \
    "$(git -C "$3" ls-tree -r HEAD | wc -l | tr -d ' ')" "$(grep -c '"child_start".*"fetch"' "$3.trace" || true)"
}
if [ "$MODE" = worktree ]; then
  WT_REF=$(git rev-parse "${WT_REF:-HEAD~400}")
  s=$(now); GIT_TRACE2_EVENT="$DIR-mid.trace" git worktree add -q --detach "$DIR-mid" "$WT_REF"; wt wt_mid_fill "$s" "$DIR-mid"
  s=$(now); fetch_rest; step fetch_rest "$s"
  pat $'/*\n'; git sparse-checkout reapply; git sparse-checkout disable
  s=$(now); GIT_TRACE2_EVENT="$DIR-whole.trace" git worktree add -q --detach "$DIR-whole" "$WT_REF"; wt wt_whole "$s" "$DIR-whole"
  WT_REF=$(git rev-parse "$WT_REF~400")
  s=$(now); git worktree add -q --no-checkout --detach "$DIR-head" "$WT_REF"
  git -C "$DIR-head" sparse-checkout set --no-cone '/*' '!/*/' '/.claude/' '/.agents/' '/.github/' >/dev/null
  GIT_TRACE2_EVENT="$DIR-head.trace" git -C "$DIR-head" checkout -q --detach "$WT_REF"; wt wt_head "$s" "$DIR-head"
  s=$(now); GIT_TRACE2_EVENT="$DIR-head.trace" git -C "$DIR-head" sparse-checkout disable; wt wt_rest "$s" "$DIR-head"
  exit 0
fi
s=$(now)
if [ "$MODE" = kill ]; then
  export -f missing fetch_rest; export DIR CHUNK
  ( timeout -s KILL "${KILL_AFTER:-15}" bash -c fetch_rest ) || true
  step fetch_killed "$s"
  s=$(now); fetch_rest; step fetch_resumed "$s"
else
  fetch_rest &
  BF=$!
  sleep 3
  P+=$'/docs/cloud/\n!/docs/cloud/*/\n'
  pat "$P"
  w=$(now); git sparse-checkout reapply; step want_docs_cloud_during_fetch "$w"
  wait "$BF"; step fetch_rest "$s"
fi
pat $'/*\n'
s=$(now); git sparse-checkout reapply; git sparse-checkout disable; step whole_from_local "$s"
