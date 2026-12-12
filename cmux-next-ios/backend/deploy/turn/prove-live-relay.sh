#!/usr/bin/env bash
# The live relay proof (RFD 0088): TURN over TLS on relay.cmux.dev:443, the leg a UDP-blocked network still passes.
# Checks, in order: the name resolves (DNS only, not proxied: the A record is the relay box), the certificate is
# valid for the name under the system roots, an Allocate over TLS succeeds, and two TLS allocations relay bytes
# to each other (no UDP leg on this side). Credentials as the Worker mints them, from ETURNAL_SECRET (the
# TURN_SELF_SECRET value) or a file holding it (TURN_CREDENTIALS_FILE), or a pair from /v1/ice in TURN_USER and
# TURN_CREDENTIAL. Then BURST (default 50) allocations at once: how many succeed, p95. Never put a credential on a
# command line a CI job echoes (a public log): environment or file only.
# CHALLENGE_ONLY=1 needs no credential (a public CI runner): TLS, then eturnal's 401 to an unauthenticated Allocate.
#   sudo TURN_CREDENTIALS_FILE=/etc/cmux-turn/secret ./prove-live-relay.sh [HOST] [PORT]
# The client-side proof is the iPhone review: `review.sh --require-turn` must report path `turn-tls` from a
# network with UDP blocked (cmux#52947); test-udp-blocked.sh is the same check against a loopback eturnal.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
host="${1:-relay.cmux.dev}" port="${2:-443}"
addr="$(getent ahostsv4 "$host" | awk 'NR==1{print $1}' || true)"
[[ -n "$addr" ]] || { echo "FAIL: $host does not resolve (DNS not set yet?)" >&2; exit 1; }
echo "dns: $host -> $addr"
if [[ "${CHALLENGE_ONLY:-0}" == 1 ]]; then
  python3 -I "$here/turn_tls_allocate.py" "$host" --port "$port" --challenge-only
  exit
fi
if [[ -z "${ETURNAL_SECRET:-}" && -z "${TURN_CREDENTIAL:-}" && -z "${TURN_CREDENTIALS_FILE:-}" ]]; then
  echo "FAIL: set ETURNAL_SECRET or TURN_CREDENTIALS_FILE (the shared secret), or TURN_USER and TURN_CREDENTIAL" >&2; exit 2
fi
# Credentials stay in the environment or a file: never on this or any command line, never printed.
python3 -I "$here/turn_tls_allocate.py" "$host" --port "$port" --relay-check --burst "${BURST:-50}" \
  ${TURN_CREDENTIALS_FILE:+--credentials-file "$TURN_CREDENTIALS_FILE"}
echo "PASS: $host:$port allocates and relays over TLS"
