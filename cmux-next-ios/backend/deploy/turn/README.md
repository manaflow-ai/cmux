# Our own TURN relay

Why: Cloudflare Realtime TURN is metered at $0.05 per GB egress. Direct paths cost nothing; the relay is only
the fallback for networks that block UDP (enterprise firewalls that pass TCP 443 only). We own that fallback.

Deploy (one box per region, two to start; the client already tries every URL it is given):

1. A Hetzner-class host with a public IPv4. Point `relay.cmux.dev` (DNS only, not proxied) at it. Get a
   certificate for it (certbot) into `/etc/eturnal/tls/`.
2. Run eturnal with `eturnal.yml` (`ETURNAL_SECRET` and `RELAY_PUBLIC_IPV4` from the environment). Open
   udp+tcp 3478, udp+tcp 443, udp 61000-65535 (relay ports, kept above the ephemeral range). Direct ICE behavior is unchanged; with these URLs configured,
   the client also receives own-relay candidates and its ICE agent can use them when direct ICE is not viable.
3. Set the Worker's secrets (per env): `TURN_SELF_URLS` =
   `turn:relay.cmux.dev:3478?transport=udp,turn:relay.cmux.dev:3478?transport=tcp,turn:relay.cmux.dev:443?transport=udp,turns:relay.cmux.dev:443?transport=tcp`
   and `TURN_SELF_SECRET` = the same secret. `/v1/ice` then mints HMAC credentials locally and stops calling
   Cloudflare. Unset both to go back.
4. Check: `/v1/ice` lists the URLs, and a dial from a UDP-blocked network reports path `turn-tls`
   (`review.sh --require-turn`, cmux#52947).

## One-script deploy and the UDP-blocked proof

- `install.sh` (root, any systemd Linux box): downloads eturnal, renders `eturnal.yml` from `ETURNAL_SECRET`,
  the box's public IPv4 and the TLS certificate, and starts the `eturnal` systemd unit.
  `ETURNAL_SECRET=... RELAY_DOMAIN=relay.cmux.dev ./install.sh`. `cloud-init.yaml` is the same as user-data.
  Buying the host, the DNS name and the certificate is Leo's list (RFD 0088 "What to buy").
- `test-udp-blocked.sh` (any Linux, no root): starts a real eturnal with only a TLS listener and runs the
  client with UDP blocked; it fails unless both sides report path `turn-tls`.
  `cmux-ci test -- cmux-next-ios/backend/deploy/turn/test-udp-blocked.sh`.
- `prove-live-relay.sh [HOST] [PORT]` (any host, no root): the live check against a deployed relay's TLS 443
  (default `relay.cmux.dev:443`). DNS, the certificate under the system roots, an Allocate over TLS, two TLS
  allocations relaying 1200 bytes to each other, then `BURST` (default 50) allocations at once with p95
  (`turn_tls_allocate.py`, stdlib only, no UDP on this side). Credentials come only from the environment or a
  file (`ETURNAL_SECRET`, `TURN_CREDENTIALS_FILE`, or `TURN_USER`/`TURN_CREDENTIAL` from `/v1/ice`), never a
  command line and never printed. `CHALLENGE_ONLY=1` needs none (a public CI runner): TLS, eturnal's 401, and a
  STUN Binding showing the address eturnal sees, which fails on loopback (PROXY protocol off).

## A box whose 443 already serves the web

The web server keeps 443 and splits it by SNI: `relay.cmux.dev` goes on as raw TCP to eturnal's own TLS listener
on loopback, and eturnal terminates TLS (for example Caddy layer4). The web server also holds udp 443 (HTTP/3), so
there is no udp 443 listener:

    ETURNAL_SECRET_FILE=/etc/cmux-turn/secret LISTEN_IP=<public IPv4> TLS_IP=127.0.0.1 TLS_PORT=5349 UDP_443=0 \
      TLS_CERT=/etc/letsencrypt/live/relay.cmux.dev/fullchain.pem TLS_KEY=/etc/letsencrypt/live/relay.cmux.dev/privkey.pem \
      ./install.sh

A certificate outside `/etc/eturnal/tls` (certbot's, or Caddy's under `/var/lib/caddy`) is copied there, since
eturnal's own user cannot read the original; `eturnal-cert-sync.path` recopies it and restarts eturnal whenever the
source folder changes (a renewal), with a daily timer behind it. A cert tool that already keeps a group-readable
copy and runs hooks after a renewal takes `TLS_GROUP=<its group> TLS_HOOK_DIR=<its run-parts folder>` instead:
eturnal joins the group, reads the files in place, and its restart goes in the hook folder.

`TLS_PROXY=1` renders `proxy_protocol: true` on the TLS listener, for a front that sends a PROXY header
(caddy-l4 `proxy_protocol v2`): eturnal then sees each client's address, not loopback. Change both together.

stun opens its TCP/TLS listeners with Erlang's default backlog of 5, and Erlang has no setting for it, so
`eturnal-backlog` (run after each start) re-listens those sockets at 1024 (`ss -ltn` shows it as Send-Q).

eturnal reads `ETURNAL_SECRET_FILE` again at every start, so a secret change is: write the file,
`systemctl restart eturnal`. A colon list (`/etc/cmux-turn/secret:/etc/cmux-turn/secret.tmp`) takes the first
non-empty file, so a temporary secret gives way to the real one without another install.
`TURN_SELF_URLS` then lists no `turn:...:443?transport=udp`.
