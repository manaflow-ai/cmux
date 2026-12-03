#!/usr/bin/env bash
# Prove cmux-vmd's abuse limits (SMTP block, connection rate, bandwidth cap, egress pool,
# quarantine, allow-list) on real nftables. Root via sudo; everything runs in a private network
# and mount namespace (`unshare -n -m --propagation private`), so the host's own firewall,
# routes and /run/netns are untouched.
#
#   scripts/cmux-vmd/abuse-limits-test.sh            # build the test, then run it
#   scripts/cmux-vmd/abuse-limits-test.sh BINARY     # run an already-built test binary
set -euo pipefail
cd "$(dirname "$0")/../../cmux-tui"
bin="${1:-}"
if [[ -z "$bin" ]]; then
  bin=$(cargo test -p cmux-vmd --test abuse_limits_root --no-run --message-format=json 2>/dev/null \
    | jq -r 'select(.profile.test == true and .target.name == "abuse_limits_root") | .executable' | tail -1)
fi
[[ -x "$bin" ]] || { echo "no test binary: $bin" >&2; exit 2; }
exec sudo unshare -n -m --propagation private sh -c '
  mkdir -p /run/netns && mount -t tmpfs tmpfs /run/netns &&
  exec "$0" --ignored --test-threads=1 --nocapture' "$bin"
