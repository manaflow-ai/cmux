#!/usr/bin/env bash
# Throwaway: the live and the new cmux-tui-fmt.sh on this tree, with the real cargo.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$root/cmux-tui"
for v in live new; do bash "$root/scripts/proof/fmt-$v.sh" --check > "/tmp/fmt-$v.$$" 2>&1; rc=$?; echo "PROOF $v exit $rc"; grep -aE "not a member|^Diff in|error" "/tmp/fmt-$v.$$" | head -5; [ $v = new ] && last=$rc; done
exit "$last"
