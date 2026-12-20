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
# limit=SECONDS of the test (default 900), fails the job loud.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
base=""; mb=64; out=/tmp/pack-update-seal-out; limit=900
for arg in "$@"; do case "$arg" in
  base=*) base="${arg#base=}" ;; mb=*) mb="${arg#mb=}" ;; out=*) out="${arg#out=}" ;; limit=*) limit="${arg#limit=}" ;;
  *) echo "unknown arg $arg" >&2; exit 2 ;;
esac; done
[ -n "$base" ] || { echo "base=SHA needed" >&2; exit 2; }
mkdir -p "$out"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
# A fleet job holds only its own tree, no origin: then the base files come from GitHub.
depth=()  # --depth only in an already-shallow checkout, so a full clone stays full
[[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
base_file() {
  if git cat-file -e "$base^{commit}" 2>/dev/null || git fetch --no-recurse-submodules --quiet ${depth[@]+"${depth[@]}"} origin "$base" 2>/dev/null; then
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
  # The test profile the fleet keeps warm: acpmux at opt-level 0, its dependencies (blake3, zstd, serde) at 3.
  # Release (LTO, one codegen unit) and gate builds of acpmux ran past the job's hour from cold. The count of
  # re-hashed segments does not depend on the profile; the seconds are this profile's.
  echo "[$1] build"
  set +e
  (cd cmux-tui && ACPMUX_TEST_SHARD=hub cargo test --locked -p acpmux --lib --no-run) >"$log" 2>&1
  status=$?
  echo "[$1] build exit=$status after $((SECONDS - started))s"
  if [ "$status" -ne 0 ]; then
    set -e; echo "[$1] FAILED to build; its last 80 lines:"; tail -n 80 "$log" | sed "s/^/[$1] /"; exit 1
  fi
  # By name alone: the module's path (`hub::transfer_history::...`) is not the file's.
  local listed
  listed=$(cd cmux-tui && ACPMUX_TEST_SHARD=hub cargo test --locked -p acpmux --lib -- --list --ignored 2>/dev/null \
    | grep 'duress_first_seal_after_a_nightly_update' || true)
  echo "[$1] listed: ${listed:-none}"
  if [ -z "$listed" ]; then set -e; echo "[$1] FAILED: the test is not in the binary"; exit 1; fi
  started=$SECONDS
  (cd cmux-tui && ACPMUX_TEST_SHARD=hub ACPMUX_DURESS_SYNTH_MB="$mb" \
    timeout "$limit" cargo test --locked -p acpmux --lib -- --ignored --nocapture \
    duress_first_seal_after_a_nightly_update) 2>&1 | tee -a "$log" | sed "s/^/[$1] /"
  status=${PIPESTATUS[0]}
  set -e
  echo "[$1] test exit=$status after $((SECONDS - started))s"
  # A filter that names no test passes with "running 0 tests": that is a failure here too.
  if [ "$status" -ne 0 ] || ! grep -q '^DURESS' "$log"; then
    echo "[$1] FAILED: no DURESS line (exit $status; 124 is the ${limit}s limit)"
    exit 1
  fi
}
run head
for f in "${files[@]}"; do base_file "$f" >"$f.base" && mv "$f.base" "$f"; done
run base
