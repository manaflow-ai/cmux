#!/usr/bin/env bash
# The passkey-configuration fix (CEFShim/src/shim_passkey_config.mm, cmux#83085) on a fleet Mac:
#
#   cmux-ci run --class light --os macos --measurement --label measure \
#     --script scripts/measure/passkey-config-macos.sh --ref SHA --timeout 1200
#
# Runs scripts/cmux-next/test-passkey-config-mac.sh (a stub agent that never answers hangs the raw
# main-thread read and not the cached one; a stub yes or no gets through) and the header-only cache
# cases, then reads this Mac s own agent through the cache and raw (PASSKEY_CONFIG_REAL_RAW=1).
set -uo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root" || exit 4
out="$root/.build/passkey-config"
[[ ! -e "$out" ]] || mine-trash "$out"
mkdir -p "$out"
exec > >(tee "$out/run.log") 2>&1
sw_vers
rc=0
bash scripts/cmux-next/test-passkey-config-cache-cpp.sh || rc=$?
PASSKEY_CONFIG_REAL_RAW=1 bash scripts/cmux-next/test-passkey-config-mac.sh || rc=$?
echo "PKC exit $rc"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . || exit 3
exit "$rc"
