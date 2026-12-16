#!/usr/bin/env bash
# The first seal of a long growing chat after a NIGHTLY update, this checkout against a base, on one host.
# acpmux keeps a chat's pack current as its log grows (hub/pack_as_it_grows.rs); a daemon trusts the sealed
# segments an earlier daemon checked (hub/pack_trust.rs, checked.json). Until cmux PR "acpmux: a NIGHTLY
# update keeps each chat's checked pack" that trust held only for the build that wrote it, so the first
# daemon of each new build packed every growing chat whole and checked every sealed segment against the log
# again (on Leo's Mac, 2026-12-16: 12 of the first 16 CPU-minutes after a take-over).
#
# Runs the duress test `duress_first_seal_after_a_nightly_update` (pack_as_it_grows_tests.rs) twice in one job:
# HEAD, then HEAD with hub/pack_trust.rs and its tests as they are at base=REF, so both arms share the bench.
#
#   cmux-ci test --route fleet --setup rust -- bash scripts/measure/pack-update-seal.sh base=SHA [mb=512]
#
# Prints one DURESS line an arm, tagged [head] and [base]: the whole seal's time, then the update's first seal:
# extended or not, wall seconds, process CPU seconds.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=""; mb=512
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; mb=*) mb="${arg#mb=}" ;; *) echo "unknown arg $arg" >&2; exit 2 ;;
esac; done
[ -n "$base" ] || { echo "base=REF needed" >&2; exit 2; }
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
# A fleet job holds only its own tree, no origin: then the base files come from GitHub.
base_file() {
  # A depth flag is safe only in a checkout that is already shallow. On a full
  # developer checkout it writes .git/shallow for every worktree sharing the
  # object store, which breaks later merge-base and worktree operations.
  local depth=()
  if [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]]; then
    depth=(--depth=1)
  fi
  if git cat-file -e "$base^{commit}" 2>/dev/null || git fetch --quiet "${depth[@]}" origin "$base" 2>/dev/null; then
    git show "$base:$1"
  else
    curl -fsSL "https://raw.githubusercontent.com/manaflow-ai/cmux/$base/$1"
  fi
}
files=(cmux-tui/crates/acpmux/src/hub/pack_trust.rs cmux-tui/crates/acpmux/src/hub/pack_trust_tests.rs)
saved="$(mktemp -d /tmp/pack-update-seal.XXXXXX)"
for f in "${files[@]}"; do cp "$f" "$saved/$(basename "$f")"; done
restore() { for f in "${files[@]}"; do cp "$saved/$(basename "$f")" "$f"; done; }
trap restore EXIT
run() {
  (cd cmux-tui && ACPMUX_TEST_SHARD=hub ACPMUX_DURESS_SYNTH_MB="$mb" \
    cargo test --locked --release -p acpmux --lib -- --ignored --exact --nocapture \
    hub::pack_as_it_grows::tests::duress_first_seal_after_a_nightly_update 2>&1) \
    | grep -E '^DURESS|panicked|error(\[|:)' | sed "s/^/[$1] /"
}
run head
for f in "${files[@]}"; do base_file "$f" >"$f.base" && mv "$f.base" "$f"; done
run base
