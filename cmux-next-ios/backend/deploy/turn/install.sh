#!/usr/bin/env bash
# Install and start our TURN relay (eturnal) on any Linux box with systemd: one script, idempotent.
# RFD 0088. Run as root on the box (or from cloud-init.yaml). Needs: ETURNAL_SECRET (the Worker's
# TURN_SELF_SECRET) and a TLS certificate. Buying the host, the DNS name and the certificate is not this
# script's job (Leo's list); with RELAY_DOMAIN set and no cert files, it gets one from Let's Encrypt (certbot).
#
#   ETURNAL_SECRET=... RELAY_DOMAIN=relay.cmux.dev ./install.sh
#
# Optional: RELAY_PUBLIC_IPV4 (default: asked of the box's default route), TLS_CERT/TLS_KEY (default:
# /etc/eturnal/tls/fullchain.pem, privkey.pem), ETURNAL_VERSION, ETURNAL_ARCH (x64|arm64),
# ETURNAL_SECRET_FILE (a root-only file holding the secret, instead of ETURNAL_SECRET in the environment).
#
# A box whose 443 is already taken (a web server there) puts eturnal's TLS listener behind it: the front
# splits 443 by SNI and hands relay.cmux.dev to eturnal as raw TCP, and eturnal terminates TLS itself:
#   LISTEN_IP=<public IPv4> TLS_IP=127.0.0.1 TLS_PORT=5349 UDP_443=0 TLS_CERT=... TLS_KEY=... ./install.sh
# LISTEN_IP (default "::"): the 3478 and udp 443 listeners. TLS_IP/TLS_PORT (default LISTEN_IP, 443): the
# TLS listener. UDP_443=0: no udp 443 listener (the front holds udp 443, e.g. Caddy's HTTP/3).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${ETURNAL_SECRET:-}" && -n "${ETURNAL_SECRET_FILE:-}" ]]; then ETURNAL_SECRET="$(tr -d '[:space:]' < "$ETURNAL_SECRET_FILE")"; fi
: "${ETURNAL_SECRET:?set ETURNAL_SECRET or ETURNAL_SECRET_FILE (the same value as TURN_SELF_SECRET)}"
LISTEN_IP="${LISTEN_IP:-::}"
TLS_IP="${TLS_IP:-$LISTEN_IP}"
TLS_PORT="${TLS_PORT:-443}"
UDP_443="${UDP_443:-1}"
for v in "$LISTEN_IP" "$TLS_IP"; do [[ "$v" =~ ^[0-9A-Fa-f.:]+$ ]] || { echo "install.sh: listen address $v: an IP literal" >&2; exit 1; }; done
[[ "$TLS_PORT" =~ ^[0-9]+$ ]] || { echo "install.sh: TLS_PORT $TLS_PORT: a port number" >&2; exit 1; }
VERSION="${ETURNAL_VERSION:-1.12.3}"
ARCH="${ETURNAL_ARCH:-$(case "$(uname -m)" in aarch64|arm64) echo arm64 ;; *) echo x64 ;; esac)}"
PREFIX=/opt/eturnal
ETC=/etc/eturnal
TLS_CERT="${TLS_CERT:-$ETC/tls/fullchain.pem}"
TLS_KEY="${TLS_KEY:-$ETC/tls/privkey.pem}"
[[ $EUID -eq 0 ]] || { echo "install.sh: run as root" >&2; exit 1; }
case "$ETURNAL_SECRET" in *[!A-Za-z0-9_.=+/-]*) echo "install.sh: ETURNAL_SECRET: letters, digits and _.=+/- only (it goes into YAML)" >&2; exit 1 ;; esac

RELAY_PUBLIC_IPV4="${RELAY_PUBLIC_IPV4:-$(curl -fsS -4 --max-time 10 https://api.ipify.org 2>/dev/null || true)}"
[[ -n "$RELAY_PUBLIC_IPV4" ]] || { echo "install.sh: set RELAY_PUBLIC_IPV4 (could not discover it)" >&2; exit 1; }

id eturnal >/dev/null 2>&1 || useradd --system --home-dir "$PREFIX" --shell /usr/sbin/nologin eturnal
if [[ ! -x "$PREFIX/bin/eturnal" || "$(cat "$PREFIX/.version" 2>/dev/null)" != "$VERSION-$ARCH" ]]; then
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  curl -fsSL "https://eturnal.net/download/linux/eturnal-$VERSION-linux-glibc-$ARCH.tar.gz" -o "$tmp/e.tgz"
  rm -rf "$PREFIX"; mkdir -p "$PREFIX"; tar -xzf "$tmp/e.tgz" -C "$PREFIX" --strip-components=1
  echo "$VERSION-$ARCH" > "$PREFIX/.version"
fi

mkdir -p "$ETC/tls" /var/log/eturnal
if [[ ! -s "$TLS_CERT" || ! -s "$TLS_KEY" ]]; then
  : "${RELAY_DOMAIN:?no certificate at $TLS_CERT: set RELAY_DOMAIN (a certbot certificate) or TLS_CERT and TLS_KEY}"
  command -v certbot >/dev/null || { apt-get update -qq && apt-get install -y -qq certbot; }
  [[ -s "/etc/letsencrypt/live/$RELAY_DOMAIN/fullchain.pem" ]] ||
    certbot certonly --standalone -d "$RELAY_DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email
  TLS_CERT="/etc/letsencrypt/live/$RELAY_DOMAIN/fullchain.pem"; TLS_KEY="/etc/letsencrypt/live/$RELAY_DOMAIN/privkey.pem"
fi
# eturnal runs as its own user, which cannot read a key owned by certbot (root) or Caddy (caddy, 0600): it
# reads copies in $ETC/tls. eturnal-cert-sync makes them and restarts eturnal when they changed; a systemd path
# unit runs it whenever the source certificate's folder changes (a certbot or Caddy renewal), and a daily timer
# backs that up. TLS_CERT/TLS_KEY already in $ETC/tls are used as they are.
if [[ "$TLS_CERT" != "$ETC/tls/fullchain.pem" || "$TLS_KEY" != "$ETC/tls/privkey.pem" ]]; then
  cat > /usr/local/sbin/eturnal-cert-sync <<H
#!/bin/sh
# install.sh (cmux RFD 0088): copy the relay certificate where eturnal can read it; restart eturnal on a change.
set -e
src_crt="$TLS_CERT"; src_key="$TLS_KEY"
[ -s "\$src_crt" ] && [ -s "\$src_key" ] || { echo "eturnal-cert-sync: no certificate at \$src_crt" >&2; exit 1; }
if cmp -s "\$src_crt" "$ETC/tls/fullchain.pem" && cmp -s "\$src_key" "$ETC/tls/privkey.pem"; then exit 0; fi
install -m 644 -o root -g eturnal "\$src_crt" "$ETC/tls/fullchain.pem"
install -m 640 -o root -g eturnal "\$src_key" "$ETC/tls/privkey.pem"
systemctl try-restart eturnal
H
  chmod 755 /usr/local/sbin/eturnal-cert-sync
  cat > /etc/systemd/system/eturnal-cert-sync.service <<U
[Unit]
Description=Copy the relay certificate for eturnal (cmux RFD 0088)
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eturnal-cert-sync
U
  cat > /etc/systemd/system/eturnal-cert-sync.path <<U
[Unit]
Description=Watch the relay certificate for renewals (cmux RFD 0088)
[Path]
PathChanged=$TLS_CERT
PathModified=$(dirname "$TLS_CERT")
Unit=eturnal-cert-sync.service
[Install]
WantedBy=multi-user.target
U
  cat > /etc/systemd/system/eturnal-cert-sync.timer <<U
[Unit]
Description=Daily relay certificate copy check (cmux RFD 0088)
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
Unit=eturnal-cert-sync.service
[Install]
WantedBy=timers.target
U
  [[ "$TLS_CERT" != /etc/letsencrypt/live/* ]] || rm -f /etc/letsencrypt/renewal-hooks/deploy/eturnal
  /usr/local/sbin/eturnal-cert-sync
  TLS_CERT="$ETC/tls/fullchain.pem"; TLS_KEY="$ETC/tls/privkey.pem"
  sync_units=1
fi

listen="$(printf '    - {ip: "%s", port: 3478, transport: udp}\n    - {ip: "%s", port: 3478, transport: tcp}\n' "$LISTEN_IP" "$LISTEN_IP")"
[[ "$UDP_443" == 0 ]] || listen+="$(printf '\n    - {ip: "%s", port: 443, transport: udp}' "$LISTEN_IP")"
listen+="$(printf '\n    - {ip: "%s", port: %s, transport: tls, proxy_protocol: false}' "$TLS_IP" "$TLS_PORT")"

sed -e "s|@ETURNAL_SECRET@|$ETURNAL_SECRET|" -e "s|@RELAY_PUBLIC_IPV4@|$RELAY_PUBLIC_IPV4|" \
    -e "s|@TLS_CERT@|$TLS_CERT|" -e "s|@TLS_KEY@|$TLS_KEY|" "$here/eturnal.yml" |
  awk -v listen="$listen" '$0 == "@LISTEN@" { print listen; next } { print }' > "$ETC/eturnal.yml"
chown -R eturnal:eturnal /var/log/eturnal
chown root:eturnal "$ETC/eturnal.yml"; chmod 640 "$ETC/eturnal.yml"

cat > /etc/systemd/system/eturnal.service <<U
[Unit]
Description=eturnal TURN relay (cmux RFD 0088)
After=network-online.target
Wants=network-online.target

[Service]
User=eturnal
# HOME must be writable by eturnal (the Erlang VM writes its .erlang.cookie there); $PREFIX is root's.
StateDirectory=eturnal
RuntimeDirectory=eturnal
WorkingDirectory=/var/lib/eturnal
Environment=ETURNAL_ETC_DIR=$ETC HOME=/var/lib/eturnal
ExecStart=$PREFIX/bin/eturnal foreground
# TLS on 443 needs the low port without root.
AmbientCapabilities=CAP_NET_BIND_SERVICE
LimitNOFILE=65536
Restart=always
RestartSec=2
ProtectSystem=full
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload
systemctl enable eturnal >/dev/null
[[ -z "${sync_units:-}" ]] || systemctl enable --now eturnal-cert-sync.path eturnal-cert-sync.timer >/dev/null
systemctl restart eturnal
sleep 3
systemctl is-active --quiet eturnal || { journalctl -u eturnal -n 30 --no-pager >&2; exit 1; }
echo "eturnal $VERSION is up on $RELAY_PUBLIC_IPV4: udp+tcp 3478 on $LISTEN_IP$([[ "$UDP_443" == 0 ]] || echo ", udp 443"), tls on $TLS_IP:$TLS_PORT."
h="${RELAY_DOMAIN:-$RELAY_PUBLIC_IPV4}"
udp443="$([[ "$UDP_443" == 0 ]] || echo ",turn:$h:443?transport=udp")"
echo "Open udp+tcp 3478, $([[ "$UDP_443" == 0 ]] || echo "udp+")tcp 443, udp 49152-65535 in the firewall. Then set the Worker's secrets:"
echo "  TURN_SELF_SECRET=<the same secret>  TURN_SELF_URLS=turn:$h:3478?transport=udp,turn:$h:3478?transport=tcp$udp443,turns:$h:443?transport=tcp"
