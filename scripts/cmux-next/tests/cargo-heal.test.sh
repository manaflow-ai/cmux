#!/usr/bin/env bash
# scripts/lib/cargo-heal.sh: a kept Cargo target dir that lost a build
# script's output (the error cmux-next media's tour hit on one runner,
# 2026-12-03) is wiped and built once more; any other failure is not retried.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=scripts/lib/cargo-heal.sh
source "$repo_root/scripts/lib/cargo-heal.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

target="$TMP/target"
triple="$target/aarch64-apple-darwin"
out="$triple/release/build/libsqlite3-sys-f6556885c7500e62/out"

# Fake cargo: fails like the stale target while the fingerprint is there
# and its out/bindgen.rs is not; builds (and writes both) otherwise.
cat > "$TMP/cargo" <<EOF
#!/usr/bin/env bash
echo run >> "$TMP/runs"
if [[ -e "$triple/fingerprint" && ! -e "$out/bindgen.rs" ]]; then
  echo "error: couldn't read \\\`$out/bindgen.rs\\\`: No such file or directory (os error 2)" >&2
  echo "error: could not compile \\\`libsqlite3-sys\\\` (lib) due to 1 previous error" >&2
  exit 101
fi
mkdir -p "$out" "$triple/fingerprint"
: > "$out/bindgen.rs"
echo "built"
EOF
chmod 755 "$TMP/cargo"
runs() { local n; n="$(grep -c . "$TMP/runs" 2>/dev/null)" || true; echo "${n:-0}"; }

# 1. A pruned target: one failure, a wipe, one cold build that succeeds.
mkdir -p "$out" "$triple/fingerprint" "$target/release"
: > "$target/release/keep"
stdout="$(cargo_build_healing "$target" "$triple" -- "$TMP/cargo" 2>"$TMP/err")" || fail "the healed build failed: $(cat "$TMP/err")"
[[ "$(runs)" == 2 ]] || fail "want one retry, cargo ran $(runs) times"
[[ "$stdout" == built ]] || fail "the build's stdout did not pass through: $stdout"
grep -q "No such file or directory" "$TMP/err" || fail "the first failure's stderr was not shown"
grep -q "building once more, cold" "$TMP/err" || fail "the wipe was not announced"
[[ -e "$target/release/keep" ]] || fail "removed more than CLEAN_DIR"
[[ -e "$out/bindgen.rs" ]] || fail "the retry did not build"

# 2. A warm, whole target: one run, no wipe.
: > "$TMP/runs"
cargo_build_healing "$target" "$triple" -- "$TMP/cargo" >/dev/null 2>&1 || fail "a warm build failed"
[[ "$(runs)" == 1 ]] || fail "a warm build ran cargo $(runs) times"

# 3. A real compile error is returned as is, with no second build.
cat > "$TMP/broken" <<EOF
#!/usr/bin/env bash
echo run >> "$TMP/runs"
echo "error[E0308]: mismatched types" >&2
exit 101
EOF
chmod 755 "$TMP/broken"
: > "$TMP/runs"
status=0
cargo_build_healing "$target" "$triple" -- "$TMP/broken" >/dev/null 2>&1 || status=$?
[[ "$status" == 101 ]] || fail "a compile error returned $status, not cargo's 101"
[[ "$(runs)" == 1 ]] || fail "a compile error was retried"
[[ -d "$triple" ]] || fail "a compile error wiped the target"

# 4. A missing file outside the target dir is not the target's fault.
cat > "$TMP/elsewhere" <<EOF
#!/usr/bin/env bash
echo run >> "$TMP/runs"
echo "error: couldn't read \\\`$TMP/src/lib.rs\\\`: No such file or directory (os error 2)" >&2
exit 101
EOF
chmod 755 "$TMP/elsewhere"
: > "$TMP/runs"
cargo_build_healing "$target" "$triple" -- "$TMP/elsewhere" >/dev/null 2>&1 && fail "a missing source passed"
[[ "$(runs)" == 1 ]] || fail "a missing source file was retried"

# 5. CLEAN_DIR outside TARGET_DIR is refused before anything runs.
: > "$TMP/runs"
status=0
cargo_build_healing "$target" "$TMP" -- "$TMP/cargo" >/dev/null 2>&1 || status=$?
[[ "$status" == 2 && "$(runs)" == 0 ]] || fail "CLEAN_DIR outside TARGET_DIR was not refused ($status, $(runs) runs)"

# 6. A crate download through a dropped proxy: waited out and run
# again until it answers (nightly-next run 48282852235, 2026-12-09).
cat > "$TMP/offline" <<EOF
#!/usr/bin/env bash
echo run >> "$TMP/runs"
if [[ "\$(grep -c . "$TMP/runs")" -le 2 ]]; then
  echo "error: failed to download from \\\`https://static.crates.io/crates/bytemuck/1.25.2/download\\\`" >&2
  echo "" >&2
  echo "Caused by:" >&2
  echo "  [52] Server returned nothing (no headers, no data) (Empty reply from server)" >&2
  exit 101
fi
echo built
EOF
chmod 755 "$TMP/offline"
: > "$TMP/runs"
stdout="$(CARGO_HEAL_NET_WAITS="0 0 0" cargo_build_healing "$target" "$triple" -- "$TMP/offline" 2>"$TMP/err")" \
  || fail "a download failure that clears was not run again: $(cat "$TMP/err")"
[[ "$(runs)" == 3 && "$stdout" == built ]] || fail "want 3 runs ending built, got $(runs): $stdout"
grep -q "could not download a crate" "$TMP/err" || fail "the download retry was not announced"
[[ -d "$triple" ]] || fail "a download failure wiped the target"

# 7. A download failure that never clears stops after CARGO_HEAL_NET_WAITS.
: > "$TMP/runs.real"
cat > "$TMP/down" <<EOF
#!/usr/bin/env bash
echo run >> "$TMP/runs.real"
echo "error: failed to get \\\`ureq\\\` as a dependency of package \\\`optchat-host v0.1.0\\\`" >&2
echo "  [7] Couldn't connect to server (Failed to connect to 127.0.0.1 port 18435)" >&2
exit 101
EOF
chmod 755 "$TMP/down"
status=0
CARGO_HEAL_NET_WAITS="0 0" cargo_build_healing "$target" "$triple" -- "$TMP/down" >/dev/null 2>&1 || status=$?
[[ "$status" == 101 ]] || fail "a download failure that never clears returned $status, not cargo's 101"
[[ "$(grep -c . "$TMP/runs.real")" == 3 ]] || fail "want 1 run and 2 retries, got $(grep -c . "$TMP/runs.real")"

# 8. A compile error that prints a bracketed number is still not a download failure.
: > "$TMP/runs"
cat > "$TMP/bracket" <<EOF
#!/usr/bin/env bash
echo run >> "$TMP/runs"
echo "error[E0308]: mismatched types: expected [52] " >&2
exit 101
EOF
chmod 755 "$TMP/bracket"
CARGO_HEAL_NET_WAITS="0 0" cargo_build_healing "$target" "$triple" -- "$TMP/bracket" >/dev/null 2>&1 && fail "a compile error passed"
[[ "$(runs)" == 1 ]] || fail "a compile error was retried as a download failure"

echo "PASS cargo-heal"
