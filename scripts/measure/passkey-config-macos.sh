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
reports="$root/.build/passkey-config"
mkdir -p "$reports" || exit 3
out="$(mktemp -d "$reports/run.XXXXXX")" || exit 3
exec > >(tee "$out/run.log") 2>&1
sw_vers
rc=0
python3 scripts/cmux-next/test_passkey_sample.py || rc=$?
python3 scripts/cmux-next/test_passkey_platform.py || rc=$?
bash scripts/cmux-next/test-passkey-config-cache-cpp.sh || rc=$?
PASSKEY_CONFIG_REAL_RAW=1 bash scripts/cmux-next/test-passkey-config-mac.sh || rc=$?
echo "PKC exit $rc"
tar -czf "$reports/report.tgz" -C "$out" . || exit 3
exit "$rc"
