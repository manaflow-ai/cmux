#!/usr/bin/env bash
# Install and start one hop/1 relay PoP (`cmux-hop-relay serve`) on a Linux box with systemd, idempotent.
# RFD 0223 regional broker (the PoP is its region's STUN server) and RFD 0142 R4/R5 (hop/1 relay).
# Run as root on the box (or from cloud-init.yaml). Buying the host and its DNS name is not this script's job.
#
#   HOP_RELAY_SECRET=... HOP_RELAY_BIN=./cmux-hop-relay ./install.sh
#
# Needs: HOP_RELAY_SECRET (32+ bytes; the backend's HOP_RELAY_TICKET_SECRET) and HOP_RELAY_BIN (a built
# `cmux-hop-relay`, linux, this box's arch: `cargo build --release -p cmux-hop-relay` in cmux-tui/).
# Optional: HOP_RELAY_PORT (default 3479; the control port: BIND, hop/1 legs and STUN), HOP_RELAY_PUBLIC_IP
# (default: asked of the box), HOP_RELAY_HEALTH (default 127.0.0.1:3480, per-leg stats JSON).
# Ends with `cmux-hop-relay stun-check` against the installed PoP: it fails unless the PoP answers STUN.
set -euo pipefail
: "${HOP_RELAY_SECRET:?set HOP_RELAY_SECRET (the same value as the backend HOP_RELAY_TICKET_SECRET)}"
: "${HOP_RELAY_BIN:?set HOP_RELAY_BIN (a built cmux-hop-relay for this box)}"
PORT="${HOP_RELAY_PORT:-3479}"
HEALTH="${HOP_RELAY_HEALTH:-127.0.0.1:3480}"
PREFIX=/opt/cmux-hop-relay
ETC=/etc/cmux-hop-relay
[[ $EUID -eq 0 ]] || { echo "install.sh: run as root" >&2; exit 1; }
[[ ${#HOP_RELAY_SECRET} -ge 32 ]] || { echo "install.sh: HOP_RELAY_SECRET must be 32 bytes or more" >&2; exit 1; }
[[ -x "$HOP_RELAY_BIN" ]] || { echo "install.sh: $HOP_RELAY_BIN is not an executable" >&2; exit 1; }

PUBLIC_IP="${HOP_RELAY_PUBLIC_IP:-$(curl -fsS -4 --max-time 10 https://api.ipify.org 2>/dev/null || true)}"
[[ -n "$PUBLIC_IP" ]] || { echo "install.sh: set HOP_RELAY_PUBLIC_IP (could not discover it)" >&2; exit 1; }

id cmux-hop-relay >/dev/null 2>&1 || useradd --system --home-dir "$PREFIX" --shell /usr/sbin/nologin cmux-hop-relay
mkdir -p "$PREFIX/bin" "$ETC"
install -m 755 "$HOP_RELAY_BIN" "$PREFIX/bin/cmux-hop-relay.new"
mv -f "$PREFIX/bin/cmux-hop-relay.new" "$PREFIX/bin/cmux-hop-relay"
umask 077
printf '%s\n' "$HOP_RELAY_SECRET" > "$ETC/secret"
chown root:cmux-hop-relay "$ETC/secret"; chmod 640 "$ETC/secret"
cat > "$ETC/env" <<V
HOP_RELAY_PORT=$PORT
HOP_RELAY_PUBLIC_IP=$PUBLIC_IP
HOP_RELAY_HEALTH=$HEALTH
V
chmod 644 "$ETC/env"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
install -m 644 "$here/cmux-hop-relay.service" /etc/systemd/system/cmux-hop-relay.service
systemctl daemon-reload
systemctl enable cmux-hop-relay >/dev/null
systemctl restart cmux-hop-relay

# Read back: the installed PoP answers STUN on its control port (first from here, over loopback).
for _ in $(seq 1 20); do
  if "$PREFIX/bin/cmux-hop-relay" stun-check "127.0.0.1:$PORT" --tries 3 --timeout-ms 500; then
    echo "install.sh: cmux-hop-relay up on udp $PORT, relayed ports on $PUBLIC_IP."
    echo "install.sh: open udp $PORT and udp 1024-65535 (relayed ports) inbound; from outside check:"
    echo "  cmux-hop-relay stun-check $PUBLIC_IP:$PORT"
    exit 0
  fi
  sleep 0.5
done
echo "install.sh: cmux-hop-relay did not answer STUN on 127.0.0.1:$PORT" >&2
journalctl -u cmux-hop-relay -n 30 --no-pager >&2 || true
exit 1
