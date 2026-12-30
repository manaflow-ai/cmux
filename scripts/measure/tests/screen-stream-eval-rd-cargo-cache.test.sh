#!/usr/bin/env bash
# targets/rd.sh reuses $CI_SHARED_CACHE_DIR/screen-stream-eval/cmux-rd-target as CARGO_TARGET_DIR when unset,
# honors an explicit caller CARGO_TARGET_DIR, and copies the built cmux-rd binary from the chosen target dir.
set -euo pipefail

root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/screen-stream-rd-cache.XXXXXX")"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/fake-root/cmux-tui/crates/cmux-rd-host" "$work/bin" "$work/eval-bin" "$work/eval-state" "$work/shared"
: > "$work/fake-root/cmux-tui/crates/cmux-rd-host/Cargo.toml"
cat > "$work/bin/cargo" <<'CARGO'
#!/usr/bin/env bash
echo "CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-}" > "${FAKE_CARGO_LOG:?}"
mkdir -p "${CARGO_TARGET_DIR:?}/release"
printf '#!/bin/sh\necho fake-cmux-rd\n' > "${CARGO_TARGET_DIR}/release/cmux-rd"
chmod +x "${CARGO_TARGET_DIR}/release/cmux-rd"
CARGO
chmod +x "$work/bin/cargo"

# 1. Uses CI_SHARED_CACHE_DIR when CARGO_TARGET_DIR is unset
(
  unset CARGO_TARGET_DIR EVAL_PREBUILT
  export PATH="$work/bin:$PATH" EVAL_ROOT="$work/fake-root" EVAL_BIN="$work/eval-bin" \
    EVAL_STATE="$work/eval-state" CI_SHARED_CACHE_DIR="$work/shared" FAKE_CARGO_LOG="$work/log1"
  bash "$root/scripts/measure/screen-stream-eval/targets/rd.sh" build
  want="CARGO_TARGET_DIR=$work/shared/screen-stream-eval/cmux-rd-target"
  [[ "$(cat "$work/log1")" == "$want" ]] || { echo "FAIL: got $(cat "$work/log1"), want $want" >&2; exit 1; }
  [[ -x "$work/eval-bin/cmux-rd" ]] || { echo "FAIL: cmux-rd not copied to EVAL_BIN" >&2; exit 1; }
)

# 2. Honors explicit caller CARGO_TARGET_DIR
rm -f "$work/eval-bin/cmux-rd"
(
  unset EVAL_PREBUILT
  export PATH="$work/bin:$PATH" EVAL_ROOT="$work/fake-root" EVAL_BIN="$work/eval-bin" \
    EVAL_STATE="$work/eval-state" CI_SHARED_CACHE_DIR="$work/shared" \
    CARGO_TARGET_DIR="$work/explicit-target" FAKE_CARGO_LOG="$work/log2"
  bash "$root/scripts/measure/screen-stream-eval/targets/rd.sh" build
  want="CARGO_TARGET_DIR=$work/explicit-target"
  [[ "$(cat "$work/log2")" == "$want" ]] || { echo "FAIL: got $(cat "$work/log2"), want $want" >&2; exit 1; }
  [[ -x "$work/eval-bin/cmux-rd" ]] || { echo "FAIL: cmux-rd not copied from explicit target dir" >&2; exit 1; }
)

echo "PASS screen-stream-eval-rd-cargo-cache"
