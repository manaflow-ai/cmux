#!/usr/bin/env bash
# Throwaway: the live and the new cmux-tui-fmt.sh on this tree, with the real cargo.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$root/cmux-tui"
date -u; cargo --version; cargo fmt --version; date -u
last=1
for v in live new; do
  bash "$root/scripts/proof/fmt-$v.sh" > "/tmp/fmt-$v.$$" 2>&1; last=$?
  git -C "$root" diff --stat -- cmux-tui workers | tail -4
  echo "PROOF $v exit $last $(date -u +%T)"; grep -aE "not a member|^Diff in|error" "/tmp/fmt-$v.$$" | head -5
done
exit "$last"
