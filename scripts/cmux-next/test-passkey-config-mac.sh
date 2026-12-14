#!/usr/bin/env bash
# macOS only. Links CEFShim/src/shim_passkey_config.mm (no CEF) with a harness that calls
# +[ASAuthorizationWebBrowserPublicKeyCredentialManager isDeviceConfiguredForPasskeys] on the main
# thread the way Chromium does, against a stub agent:
#   - a wedged agent hangs the read without the cache (the cmux#83085 launch hang), and
#   - with the cache the read returns within its bound, and a working agent's yes or no gets through.
# Then reads this Mac's own agent both ways and prints the answers (a configured Mac reads yes).
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]] || ! command -v xcrun >/dev/null 2>&1; then
  echo "SKIP: needs macOS with xcrun"
  exit 0
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
shim="$root/Packages/macOS/CmuxNext/CEFShim"
work="$(mktemp -d "${TMPDIR:-/tmp}/passkey-config-mac.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun clang++ -std=c++20 -fno-exceptions -fno-rtti -fobjc-call-cxx-cdtors -Wall -Werror -Werror=unguarded-availability-new -O2 -I"$shim/src" \
  -o "$work/test" "$shim/tests/passkey_config_mac_test.mm" "$shim/src/shim_passkey_config.mm" \
  -framework Foundation -framework AuthenticationServices

fail=0
expect() {
  local want="$1" mode="$2" rc=0
  "$work/test" "$mode" || rc=$?
  if [[ "$rc" != "$want" ]]; then
    echo "FAIL $mode: exit $rc, want $want"
    fail=1
  fi
}
expect 3 stub-wedged-raw
expect 0 stub-wedged-cached
expect 0 stub-yes-cached
expect 0 stub-no-cached
expect 0 real-cached
if [[ "${PASSKEY_CONFIG_REAL_RAW:-0}" == 1 ]]; then
  # The real synchronous call: hangs (exit 3) on a Mac whose agent is wedged.
  "$work/test" real-raw || echo "real-raw exit $?"
fi
exit "$fail"
