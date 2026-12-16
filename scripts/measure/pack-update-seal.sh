#!/usr/bin/env bash
# The first seal of a long growing chat after a NIGHTLY update, this checkout against a base, on one host.
# acpmux keeps a chat's pack current as its log grows (hub/pack_as_it_grows.rs); a daemon trusts the sealed
# segments an earlier daemon checked (hub/pack_trust.rs, checked.json). Until cmux PR "acpmux: a NIGHTLY
# update keeps each chat's checked pack" that trust held only for the build that wrote it, so the first
# daemon of each new build packed every growing chat whole and checked every sealed segment against the log
# again (on Leo's Mac, 2026-12-16: 12 of the first 16 CPU-minutes after a take-over).
#
# Runs the duress test `duress_first_seal_after_a_nightly_update` (pack_as_it_grows_tests.rs) twice in one job:
# HEAD, then HEAD with hub/pack_trust.rs and its tests as they are at base=SHA, so both arms share the bench,
# the build and the host.
#
#   cmux-ci test --route fleet --setup rust -- bash scripts/measure/pack-update-seal.sh base=SHA [mb=64]
#
# Prints one DURESS line an arm, tagged [head] and [base]: the whole seal's time, then the update's first seal:
# extended or not, sealed segments re-hashed, wall seconds, process CPU seconds. Each arm's cargo output streams
# into the job's log (and out=DIR, default /tmp/pack-update-seal-out); an arm that fails, or runs past
# limit=SECONDS (default 1500), fails the job loud.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=""; mb=64; out=/tmp/pack-update-seal-out; limit=1500
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; mb=*) mb="${arg#mb=}" ;; out=*) out="${arg#out=}" ;; limit=*) limit="${arg#limit=}" ;;
  *) echo "unknown arg $arg" >&2; exit 2 ;;
esac; done
[ -n "$base" ] || { echo "base=SHA needed" >&2; exit 2; }
mkdir -p "$out"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
# A fleet job holds only its own tree, no origin: then the base files come from GitHub.
base_file() {
  if git cat-file -e "$base^{commit}" 2>/dev/null || git fetch --quiet --depth=1 origin "$base" 2>/dev/null; then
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
  local log="$out/$1.log" started=$SECONDS status=0
  # The gate profile: release code (opt-level 3) without release's LTO and one codegen unit for acpmux,
  # whose build alone ran past the job's hour. Every line goes to the job log and to $log.
  echo "[$1] cargo test --profile gate, log $log"
  set +e
  (cd cmux-tui && ACPMUX_TEST_SHARD=hub ACPMUX_DURESS_SYNTH_MB="$mb" \
    timeout "$limit" cargo test --locked --profile gate -p acpmux --lib -- --ignored --exact --nocapture \
    hub::pack_as_it_grows::tests::duress_first_seal_after_a_nightly_update) 2>&1 \
    | tee "$log" | grep -vE '^ +(Compiling|Downloaded|Downloading|Checking) '
  status=${PIPESTATUS[0]}
  set -e
  echo "[$1] exit=$status after $((SECONDS - started))s"
  if [ "$status" -ne 0 ] || ! grep -q '^DURESS' "$log"; then
    echo "[$1] FAILED: no DURESS line (exit $status; 124 is the ${limit}s limit)"
    exit 1
  fi
  grep '^DURESS' "$log" | sed "s/^/[$1] /"
}
run head
for f in "${files[@]}"; do base_file "$f" >"$f.base" && mv "$f.base" "$f"; done
run base
