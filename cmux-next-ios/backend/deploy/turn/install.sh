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
# ETURNAL_SECRET_FILE (root-only files holding the secret, colon-separated, the first non-empty wins; eturnal
# reads it again at every start, so swapping the secret is: write the file, `systemctl restart eturnal`).
# RELAY_MIN_PORT/RELAY_MAX_PORT (default 61000-65535): the relay ports, which the firewall opens to anyone, so
# install.sh refuses a range that overlaps the kernel's ephemeral ports (net.ipv4.ip_local_port_range): an
# open ephemeral port exposes whatever other process holds it.
# TLS_GROUP (a group that can already read TLS_CERT/TLS_KEY, e.g. a cert-sync tool's): eturnal joins it and
# reads them in place, no copy. TLS_HOOK_DIR (a run-parts folder the cert tool runs after a renewal): install.sh
# puts eturnal's restart there.
#
# A box whose 443 is already taken (a web server there) puts eturnal's TLS listener behind it: the front
# splits 443 by SNI and hands relay.cmux.dev to eturnal as raw TCP, and eturnal terminates TLS itself:
#   LISTEN_IP=<public IPv4> TLS_IP=127.0.0.1 TLS_PORT=5349 UDP_443=0 TLS_CERT=... TLS_KEY=... ./install.sh
# LISTEN_IP (default "::"): the 3478 and udp 443 listeners. TLS_IP/TLS_PORT (default LISTEN_IP, 443): the
# TLS listener. UDP_443=0: no udp 443 listener (the front holds udp 443, e.g. Caddy's HTTP/3). TLS_PROXY=1: the
# front sends a PROXY protocol header (caddy-l4 `proxy_protocol v2`), so eturnal sees each client's real address
# (its per-client limits and logs); the front and this setting change together, or every TLS client fails.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
first_secret() { local f; local IFS=:; for f in $1; do [[ -s "$f" ]] && { tr -d '[:space:]' < "$f"; return; }; done; }
if [[ -z "${ETURNAL_SECRET:-}" && -n "${ETURNAL_SECRET_FILE:-}" ]]; then ETURNAL_SECRET="$(first_secret "$ETURNAL_SECRET_FILE")"; fi
: "${ETURNAL_SECRET:?set ETURNAL_SECRET or ETURNAL_SECRET_FILE (the same value as TURN_SELF_SECRET)}"
LISTEN_IP="${LISTEN_IP:-::}"
TLS_IP="${TLS_IP:-$LISTEN_IP}"
TLS_PORT="${TLS_PORT:-443}"
UDP_443="${UDP_443:-1}"
TLS_PROXY="${TLS_PROXY:-0}"
[[ "$TLS_PROXY" == 0 || "$TLS_PROXY" == 1 ]] || { echo "install.sh: TLS_PROXY $TLS_PROXY: 0 or 1" >&2; exit 1; }
for v in "$LISTEN_IP" "$TLS_IP"; do [[ "$v" =~ ^[0-9A-Fa-f.:]+$ ]] || { echo "install.sh: listen address $v: an IP literal" >&2; exit 1; }; done
[[ "$TLS_PORT" =~ ^[0-9]+$ ]] || { echo "install.sh: TLS_PORT $TLS_PORT: a port number" >&2; exit 1; }
RELAY_MIN_PORT="${RELAY_MIN_PORT:-61000}"
RELAY_MAX_PORT="${RELAY_MAX_PORT:-65535}"
[[ "$RELAY_MIN_PORT" =~ ^[0-9]+$ && "$RELAY_MAX_PORT" =~ ^[0-9]+$ && "$RELAY_MIN_PORT" -lt "$RELAY_MAX_PORT" && "$RELAY_MAX_PORT" -le 65535 ]] ||
  { echo "install.sh: RELAY_MIN_PORT-RELAY_MAX_PORT $RELAY_MIN_PORT-$RELAY_MAX_PORT: a port range" >&2; exit 1; }
if read -r eph_lo eph_hi < /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null &&
   [[ "$RELAY_MIN_PORT" -le "$eph_hi" && "$RELAY_MAX_PORT" -ge "$eph_lo" ]]; then
  echo "install.sh: relay ports $RELAY_MIN_PORT-$RELAY_MAX_PORT overlap the ephemeral ports $eph_lo-$eph_hi" \
    "(net.ipv4.ip_local_port_range); opening them would expose other processes' sockets. Move one of the two." >&2
  exit 1
fi
VERSION="${ETURNAL_VERSION:-1.12.3}"
ARCH="${ETURNAL_ARCH:-$(case "$(uname -m)" in (aarch64|arm64) echo arm64 ;; (*) echo x64 ;; esac)}"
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
if [[ -n "${TLS_GROUP:-}" ]]; then
  getent group "$TLS_GROUP" >/dev/null || { echo "install.sh: TLS_GROUP $TLS_GROUP: no such group" >&2; exit 1; }
  usermod -aG "$TLS_GROUP" eturnal
  systemctl disable --now eturnal-cert-sync.path eturnal-cert-sync.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/eturnal-cert-sync.{service,path,timer} /usr/local/sbin/eturnal-cert-sync
  if [[ -n "${TLS_HOOK_DIR:-}" ]]; then  # run-parts names: no dot
    printf '#!/bin/sh\n# install.sh (cmux RFD 0088): eturnal rereads the renewed certificate.\nsystemctl try-restart eturnal\n' \
      > "$TLS_HOOK_DIR/eturnal"
    chmod 755 "$TLS_HOOK_DIR/eturnal"
  fi
elif [[ "$TLS_CERT" != "$ETC/tls/fullchain.pem" || "$TLS_KEY" != "$ETC/tls/privkey.pem" ]]; then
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
listen+="$(printf '\n    - {ip: "%s", port: %s, transport: tls, proxy_protocol: %s}' "$TLS_IP" "$TLS_PORT" \
  "$([[ "$TLS_PROXY" == 1 ]] && echo true || echo false)")"

sed -e "s|@ETURNAL_SECRET@|$ETURNAL_SECRET|" -e "s|@RELAY_PUBLIC_IPV4@|$RELAY_PUBLIC_IPV4|" \
    -e "s|@TLS_CERT@|$TLS_CERT|" -e "s|@TLS_KEY@|$TLS_KEY|" \
    -e "s|@RELAY_MIN_PORT@|$RELAY_MIN_PORT|" -e "s|@RELAY_MAX_PORT@|$RELAY_MAX_PORT|" "$here/eturnal.yml" |
  awk -v listen="$listen" '$0 == "@LISTEN@" { print listen; next } { print }' > "$ETC/eturnal.yml"
chown -R eturnal:eturnal /var/log/eturnal
chown root:eturnal "$ETC/eturnal.yml"; chmod 640 "$ETC/eturnal.yml"
install -m 755 "$here/eturnal-backlog" /usr/local/sbin/eturnal-backlog
# blacklist_peers keeps peers off private ranges, but the box's own public addresses are not private: a client
# could relay to this host's other UDP services. Peers on this host may only be relay ports (another client's
# allocation here), enforced in the kernel for eturnal's relay sockets, IPv4 and IPv6, loaded before each start.
command -v nft >/dev/null || { apt-get update -qq && apt-get install -y -qq nftables; }
cat > "$ETC/relay-guard.nft" <<N
# install.sh (cmux RFD 0088): eturnal's relay sockets reach this host only on relay ports.
table inet eturnal_relay_guard
delete table inet eturnal_relay_guard
table inet eturnal_relay_guard {
  chain out {
    type filter hook output priority 0; policy accept;
    meta skuid eturnal udp sport $RELAY_MIN_PORT-$RELAY_MAX_PORT fib daddr type local udp dport != $RELAY_MIN_PORT-$RELAY_MAX_PORT counter reject
  }
}
N
nft -c -f "$ETC/relay-guard.nft"
# With ETURNAL_SECRET_FILE, the unit rewrites the secret line from the file before each start (as root: "+").
pre=""
if [[ -n "${ETURNAL_SECRET_FILE:-}" ]]; then
  cat > /usr/local/sbin/eturnal-secret <<H
#!/bin/bash
# install.sh (cmux RFD 0088): put the first non-empty of $ETURNAL_SECRET_FILE into $ETC/eturnal.yml.
set -euo pipefail
$(declare -f first_secret)
s="\$(first_secret "$ETURNAL_SECRET_FILE")"
[[ -n "\$s" ]] || { echo "eturnal-secret: no secret in $ETURNAL_SECRET_FILE" >&2; exit 1; }
case "\$s" in *[!A-Za-z0-9_.=+/-]*) echo "eturnal-secret: letters, digits and _.=+/- only" >&2; exit 1 ;; esac
sed -i "s|^  secret: .*|  secret: \"\$s\"|" "$ETC/eturnal.yml"
H
  chmod 700 /usr/local/sbin/eturnal-secret
  pre="ExecStartPre=+/usr/local/sbin/eturnal-secret"
fi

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
ExecStartPre=+$(command -v nft) -f $ETC/relay-guard.nft
$pre
ExecStart=$PREFIX/bin/eturnal foreground
# stun listens with Erlang's default backlog of 5; eturnal-backlog re-listens the TCP/TLS sockets at 1024 (root).
ExecStartPost=+/usr/local/sbin/eturnal-backlog 3478 $TLS_PORT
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
echo "Open udp+tcp 3478, $([[ "$UDP_443" == 0 ]] || echo "udp+")tcp 443, udp $RELAY_MIN_PORT-$RELAY_MAX_PORT in the firewall. Then set the Worker's secrets:"
echo "  TURN_SELF_SECRET=<the same secret>  TURN_SELF_URLS=turn:$h:3478?transport=udp,turn:$h:3478?transport=tcp$udp443,turns:$h:443?transport=tcp"
