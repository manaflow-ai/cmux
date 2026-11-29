#!/bin/bash
# lane ios-lean-pty-pixel-matrix: regenerate the phone fixtures, then run the crate's tests.
set -euo pipefail
root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
out=$(mktemp -d)
mkdir -p "$out/parity" "$out/bench"
cd "$root/cmux-tui"
HYBRID_PARITY_EXPORT_DIR="$out/parity" HYBRID_EXPORT_DIR="$out/bench" \
  cargo test -p cmux-agent-cli-render --test parity -- the_phones_parity_fixtures_hold_and_are_current export_sessions_for_the_phone_bench 2>&1 | tail -15
cp "$out"/parity/*.json "$root/cmux-next-ios/verify/agent-cli-hybrid/parity/"
cp "$out"/bench/*.json "$root/cmux-next-ios/verify/agent-cli-hybrid/"
echo "=== render tests"
cargo test -p cmux-agent-cli-render 2>&1 | grep -E "^test result|FAILED|panicked|^error" || true
cargo test -p cmux-agent-cli-render 2>&1 >/dev/null
echo "=== core hybrid tests"
cargo test -p cmux-tui-core agent_cli_hybrid 2>&1 | grep -E "^test result|FAILED|panicked|^error" || true
cargo test -p cmux-tui-core agent_cli_hybrid >/dev/null 2>&1
echo "=== FIXTURES-BEGIN"
tar czf - -C "$root" cmux-next-ios/verify/agent-cli-hybrid | base64 -w0
echo
echo "=== FIXTURES-END"
