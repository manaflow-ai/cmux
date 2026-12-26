#!/usr/bin/env bash
# The daemon job (fast-test profile) and the base run (default profile) save and restore under keys of their own: neither's
# key starts with the other's prefix. Until 2026-12-26 they shared one, and a "hit" was often the other's build.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
repo="$TMP/repo"
mkdir -p "$repo/scripts/ci" "$repo/cmux-tui"
cp "$ROOT/scripts/ci/cmux-tui-test-target.sh" "$ROOT/scripts/ci/timeout.sh" "$repo/scripts/ci/"
[[ ! -d "$ROOT/scripts/ci/lib" ]] || cp -R "$ROOT/scripts/ci/lib" "$repo/scripts/ci/lib"
touch "$repo/cmux-tui/rust-toolchain.toml" "$repo/scripts/ci/zig-tarballs.sha256"
# In place of the bucket: write down the key and the prefix it was asked for, and miss.
printf '#!/usr/bin/env bash\necho "$3 $4" > "$ASKED"\n' > "$repo/scripts/ci/r2-cache.sh"
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET_DIR CARGO_BUILD_BUILD_DIR
asked() { # JOB
  env GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux GITHUB_JOB="$1" ASKED="$TMP/asked.$2" \
    CMUX_TUI_TEST_TARGET_MIN_FREE_GIB=0 bash "$repo/scripts/ci/cmux-tui-test-target.sh" restore >"$TMP/log.$2" 2>&1 || true
  [[ -s "$TMP/asked.$2" ]] || { echo "FAIL: $1 asked the bucket nothing"; cat "$TMP/log.$2"; exit 1; }
}
asked cmux-next-daemon-tests daemon
asked linux base
asked "" none
read -r daemon_key daemon_prefix < "$TMP/asked.daemon"
read -r base_key base_prefix < "$TMP/asked.base"
read -r _ none_prefix < "$TMP/asked.none"
[[ "$daemon_key" != "$base_prefix"* && "$base_key" != "$daemon_prefix"* ]] ||
  { echo "FAIL: the daemon job and the base run read each other's builds: $daemon_key, $base_key"; exit 1; }
[[ "$base_prefix" == cmux-next-daemon-tests-cargo-v1-* && "$none_prefix" == "$base_prefix" ]] ||
  { echo "FAIL: the other callers' prefix changed: $base_prefix, $none_prefix"; exit 1; }
[[ "$daemon_key" == "$daemon_prefix"* ]] || { echo "FAIL: the daemon job's key is not under its own prefix"; exit 1; }
echo "cmux-tui-test-target-key.test.sh: PASS"
