#!/usr/bin/env bash
# The live relay proof (RFD 0088): TURN over TLS on relay.cmux.dev:443, the leg a UDP-blocked network still passes.
# Checks, in order: the name resolves (DNS only, not proxied: the A record is the relay box), the certificate is
# valid for the name under the system roots, an Allocate over TLS succeeds, and two TLS allocations relay bytes
# to each other (no UDP leg on this side). Credentials as the Worker mints them, from ETURNAL_SECRET (the
# TURN_SELF_SECRET value), or a pair from /v1/ice in TURN_USER and TURN_CREDENTIAL.
#   ETURNAL_SECRET=... ./prove-live-relay.sh [HOST] [PORT]
# The client-side proof is the iPhone review: `review.sh --require-turn` must report path `turn-tls` from a
# network with UDP blocked (cmux#52947); test-udp-blocked.sh is the same check against a loopback eturnal.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
host="${1:-relay.cmux.dev}" port="${2:-443}"
addr="$(getent ahostsv4 "$host" | awk 'NR==1{print $1}' || true)"
[[ -n "$addr" ]] || { echo "FAIL: $host does not resolve (DNS not set yet?)" >&2; exit 1; }
echo "dns: $host -> $addr"
creds=()
if [[ -n "${TURN_USER:-}" && -n "${TURN_CREDENTIAL:-}" ]]; then creds=(--user "$TURN_USER" --credential "$TURN_CREDENTIAL")
elif [[ -n "${ETURNAL_SECRET:-}" ]]; then creds=(--secret "$ETURNAL_SECRET")
else echo "FAIL: set ETURNAL_SECRET, or TURN_USER and TURN_CREDENTIAL from /v1/ice" >&2; exit 2; fi
ETURNAL_SECRET="${ETURNAL_SECRET:-}" python3 -I "$here/turn_tls_allocate.py" "$host" --port "$port" --relay-check "${creds[@]}"
echo "PASS: $host:$port allocates and relays over TLS"
