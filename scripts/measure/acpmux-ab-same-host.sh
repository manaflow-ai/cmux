#!/usr/bin/env bash
# Same-host A/B of the acpmux per-session slope: builds acpmux at HEAD (A) and
# with PATCH applied (B), then runs the slope harness A B A B on this one host,
# so runner-to-runner noise cancels out.
# usage: acpmux-ab-same-host.sh patch=PATH [rounds=2] [slope args...]
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
patch=""; rounds=2; rest=()
for arg in "$@"; do case "$arg" in
  patch=*) patch="${arg#patch=}" ;; rounds=*) rounds="${arg#rounds=}" ;; *) rest+=("$arg") ;;
esac; done
[ -f "$patch" ] || { echo "AB: patch=PATH needed" >&2; exit 2; }
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
out="$(mktemp -d)"
build() { (cd cmux-tui && CARGO_PROFILE_RELEASE_DEBUG=line-tables-only RUSTFLAGS="${RUSTFLAGS:-} -C force-frame-pointers=yes" cargo build --locked --release -p acpmux --bin acpmux 2>&1 | tail -n 2); }
target="$(cd cmux-tui && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
build; cp "$target/release/acpmux" "$out/acpmux-A"
git apply "$patch"; build; cp "$target/release/acpmux" "$out/acpmux-B"; git apply -R "$patch"
for r in $(seq 1 "$rounds"); do for v in A B; do
  echo "AB round=$r variant=$v"
  bash scripts/measure/acpmux-session-slope-linux.sh acpmux_bin="$out/acpmux-$v" "${rest[@]}" 2>&1 \
    | sed -E "s/^(SLOPE(-FIT)?) /\1 [$v r$r] /" | grep -E '^SLOPE|^AB|error' || true
done; done
