#!/usr/bin/env bash
# scripts/ci/llvm-r2.sh gives macos-cross.sh the pinned LLVM 21 from the CI cache bucket: Ubuntu's clang 19 left
# 10 aws-lc functions exported that Apple clang 21 strips (macos-cross-parity job 149741647929). fetch restores
# and checks the tree against the pin, fails on a miss or a mismatch (no third-party download at build time),
# and macos-cross.sh runs the tools of the LLVM_BIN it is given.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/ci/llvm-r2.sh"
TMP="$(mktemp -d)"
server_pid=""
cleanup() { [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The real local-first Rust component helper is shared by toolchain setup
# and FFI parity. Exercise it without a Rust install, SDK, or network.
(
  repo_root="$TMP/component-repo"
  mkdir -p "$repo_root/cmux-tui" "$TMP/component-bin"
  export PATH="$TMP/component-bin:$PATH" CALL_LOG="$TMP/component-calls"
  cat > "$TMP/component-bin/rustup" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "$PWD" "${RUSTUP_AUTO_INSTALL:-unset}" "$*" >> "$CALL_LOG"
case "$*" in
  'component list --installed') printf '%s\n' "$INSTALLED"; exit "$LIST_STATUS" ;;
  'component add llvm-tools') exit "$ADD_STATUS" ;;
  *) exit 99 ;;
esac
SH
  chmod +x "$TMP/component-bin/rustup"
  source <(sed -n '/^ensure_rust_llvm_tools() {/,/^}/p' "$ROOT/scripts/ci/macos-cross.sh")
  check_component() {
    local label="$1" want_add="$2" want_status="$3" rc=0 count
    export INSTALLED="$4" LIST_STATUS="$5" ADD_STATUS="$6"
    : > "$CALL_LOG"
    ensure_rust_llvm_tools || rc=$?
    [[ "$rc" == "$want_status" ]] || fail "$label: status $rc"
    count=$(grep -cF 'component add llvm-tools' "$CALL_LOG" || true)
    [[ "$count" == "$want_add" ]] || fail "$label: $count add calls"
    grep -Fxq "$repo_root/cmux-tui|0|component list --installed" "$CALL_LOG" || fail "$label: local probe"
  }
  check_component installed 0 0 'llvm-tools-x86_64-unknown-linux-gnu' 0 0
  check_component preview 0 0 'llvm-tools-preview-aarch64-unknown-linux-gnu' 0 0
  check_component bare 0 0 'llvm-tools' 0 0
  check_component missing 1 0 'rustfmt-x86_64-unknown-linux-gnu' 0 0
  check_component failed-list 1 0 'llvm-tools-x86_64-unknown-linux-gnu' 1 0
  check_component failed-add 1 17 'rustfmt-x86_64-unknown-linux-gnu' 0 17
)
[[ "$(grep -c '^  ensure_rust_llvm_tools$' "$ROOT/scripts/ci/macos-cross.sh")" == 2 ]] \
  || fail "both cross-toolchain and FFI parity must check components locally"
echo "PASS local-first llvm-tools (6 cases)"

# The real pin is well-formed.
for k in version upstream_sha256 tree_sha256; do
  grep -qE "^$k [0-9a-f.]+$" "$ROOT/scripts/ci/llvm-toolchain.pin" || fail "llvm-toolchain.pin lacks $k"
done
grep -qx 'version 21\.[0-9]*\.[0-9]*' "$ROOT/scripts/ci/llvm-toolchain.pin" || fail "the pin is not LLVM 21"

# A fake slim tree and a pin of it.
mkdir -p "$TMP/src/bin" "$TMP/src/lib/clang/21/include"
printf '#!/bin/sh\necho "clang version 21.1.8"\n' > "$TMP/src/bin/clang-21"
chmod +x "$TMP/src/bin/clang-21"
ln -s clang-21 "$TMP/src/bin/clang"
echo header > "$TMP/src/lib/clang/21/include/stddef.h"
digest="$(bash "$SCRIPT" digest "$TMP/src")"
[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail "digest printed $digest"
printf 'version 21.1.8\nupstream_sha256 %s\ntree_sha256 %s\n' "$(printf '0%.0s' {1..64})" "$digest" > "$TMP/pin"
key="llvm-slim-v1-21.1.8-$(cut -c1-16 <<<"$digest")"
mkdir -p "$TMP/bucket/v1/Linux-X64/objects"
tar -czf "$TMP/bucket/v1/Linux-X64/objects/$key.tar.gz" -C "$TMP/src" .

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$TMP/bucket" >/dev/null 2>&1 &
server_pid=$!
for _ in $(seq 50); do curl -fsS "http://127.0.0.1:$port/" >/dev/null 2>&1 && break; sleep 0.1; done
export CMUX_LAN_CACHE_SOCKET="$TMP/none.sock" LLVM_R2_URL="http://127.0.0.1:$port" LLVM_PIN_FILE="$TMP/pin"

# fetch restores the tree, checks it and prints its bin directory last.
out="$(bash "$SCRIPT" fetch "$TMP/llvm" 2>&1)" || fail "fetch failed: $out"
[[ "$(tail -1 <<<"$out")" == "$TMP/llvm/bin" ]] || fail "fetch did not print the bin dir: $out"
grep -q "restored $key" <<<"$out" || fail "fetch did not say it restored: $out"
# A second fetch reuses the tree.
out="$(bash "$SCRIPT" fetch "$TMP/llvm" 2>&1)" || fail "refetch failed: $out"
grep -q "already holds" <<<"$out" || fail "refetch did not reuse: $out"

# A tree that differs from the pin fails.
printf 'version 21.1.8\nupstream_sha256 0\ntree_sha256 %s\n' "$(printf 'f%.0s' {1..64})" > "$TMP/badpin"
cp "$TMP/bucket/v1/Linux-X64/objects/$key.tar.gz" "$TMP/bucket/v1/Linux-X64/objects/llvm-slim-v1-21.1.8-ffffffffffffffff.tar.gz"
if out="$(LLVM_PIN_FILE="$TMP/badpin" bash "$SCRIPT" fetch "$TMP/bad" 2>&1)"; then fail "a mismatched tree passed: $out"; fi
grep -q "not the pinned" <<<"$out" || fail "mismatch did not say so: $out"

# A miss fails and names the seed.
printf 'version 21.9.9\nupstream_sha256 0\ntree_sha256 %s\n' "$digest" > "$TMP/misspin"
if out="$(LLVM_PIN_FILE="$TMP/misspin" bash "$SCRIPT" fetch "$TMP/miss" 2>&1)"; then fail "a miss passed: $out"; fi
grep -q "llvm-r2.sh seed" <<<"$out" || fail "a miss did not name the seed: $out"

# macos-cross.sh takes the LLVM_BIN it is given (the apt LLVM only by default).
grep -qF 'LLVM_BIN="${LLVM_BIN:-/usr/lib/llvm-$LLVM_VERSION/bin}"' "$ROOT/scripts/ci/macos-cross.sh" \
  || fail "macos-cross.sh ignores LLVM_BIN"
echo "PASS test_ci_llvm_r2"
