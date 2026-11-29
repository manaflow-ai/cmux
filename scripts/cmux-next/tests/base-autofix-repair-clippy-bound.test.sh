#!/usr/bin/env bash
# base-autofix-repair.sh bounds cargo clippy --fix. Run 46290120348 (2026-11-29): clippy over the full
# workspace and its second pass ran the autofix job into its 65-minute timeout before cargo fmt, so a fmt red
# stayed on feat-cmux-next all day. Past CMUX_BASE_AUTOFIX_CLIPPY_SECONDS the clippy edits are undone and
# the repair (cargo fmt among it) still runs.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-repair.sh"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
fail() { echo "FAIL: $*" >&2; exit 1; }

repo="$tmp/repo"
lib=cmux-tui/crates/x/src/lib.rs
mkdir -p "$repo/$(dirname "$lib")"
echo 'fn x() {}' > "$repo/$lib"
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" commit -qm init
echo "$lib" > "$tmp/changed.txt"

# The fake clippy edits lib.rs, then hangs (FAKE_CLIPPY=slow) or returns at once (fast).
cat > "$tmp/clippy" <<'CLIPPY'
#!/usr/bin/env bash
repo="$2"
echo '// clippy edit' >> "$repo/cmux-tui/crates/x/src/lib.rs"
[[ "$FAKE_CLIPPY" == slow ]] && exec sleep 60
exit 0
CLIPPY
# The fake repair records that it ran, with its arguments.
cat > "$tmp/autofix" <<'AUTOFIX'
#!/usr/bin/env bash
echo "$*" > "$REPAIR_RAN"
AUTOFIX
chmod +x "$tmp/clippy" "$tmp/autofix"

run() {
  rm -f "$tmp/ran"
  FAKE_CLIPPY="$1" REPAIR_RAN="$tmp/ran" CLIPPY=true FMT=true CLIPPY_CHANGED="$tmp/changed.txt" \
    CMUX_BASE_AUTOFIX_CLIPPY="$tmp/clippy" CMUX_BASE_AUTOFIX_SCRIPT="$tmp/autofix" \
    CMUX_BASE_AUTOFIX_CLIPPY_SECONDS=2 bash "$script" "$repo"
}

start=$(date +%s)
out="$(run slow)"
(( $(date +%s) - start < 30 )) || fail "the slow clippy was not cut at its bound"
[[ -f "$tmp/ran" ]] || fail "the repair (cargo fmt) did not run after clippy ran past its bound"
grep -q -- '--no-fmt' "$tmp/ran" && fail "FMT=true must leave cargo fmt on: $(cat "$tmp/ran")"
grep -qF 'left: cargo clippy --fix ran past 2s' <<<"$out" || fail "no left: line for the cut clippy: $out"
git -C "$repo" diff --quiet || fail "the cut clippy's partial edits were not undone"

out="$(run fast)"
[[ -f "$tmp/ran" ]] || fail "the repair did not run after a clippy that finished"
grep -qF 'clippy edit' "$repo/$lib" || fail "a clippy that finished in time must keep its edits"
grep -q 'left:' <<<"$out" && fail "a clippy that finished in time reports nothing left: $out"
echo "ok: base-autofix-repair bounds cargo clippy --fix and still runs cargo fmt"
