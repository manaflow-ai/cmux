# Deploying a hop/1 relay PoP

One `cmux-hop-relay serve` per region. Each is two things at once:

- RFD 0223's regional broker: its control port answers RFC 5389 binding requests with the sender's public address,
  so it is the region's STUN server and the direct race needs no third-party STUN.
- RFD 0142 R4/R5's hop/1 relay (docs/cmux-next/relay-pop-hop.md): BIND allocations with a relayed UDP port each.

## Deploy

1. A Linux box with systemd and a public IPv4, in the region. Open udp 3479 (control) and udp 1024-65535 (relayed
   ports) inbound. A DNS name (`pop-REGION.relay.cmux.dev`, DNS only) is optional; the address works too.
2. Build for it: `cargo build --release -p cmux-hop-relay` in `cmux-tui/`.
   On a box that must not build Rust (a shared fleet host, a lane VM), build it on the org's runners from a PR
   of yours and download it: `lane-gh ci manaflow-ai/cmux PR --artifact DIR -- bash -c 'set -e; cd cmux-tui;
   cargo build --release -p cmux-hop-relay; t=$(cargo metadata --format-version 1 --no-deps | python3 -c
   "import json,sys; print(json.load(sys.stdin)[\"target_directory\"])"); cp "$t/release/cmux-hop-relay"
   "$FAST_CHECKS_OUT/"'`. The runners set their own target directory (not `target/`), hence `cargo metadata`.
   They are x86_64 Ubuntu, so the binary runs on an x86_64 box with the same or newer glibc.
3. On the box, as root: `HOP_RELAY_SECRET=... HOP_RELAY_BIN=./cmux-hop-relay ./install.sh`. `cloud-init.yaml`
   does the same as user-data. The script ends by asking the installed PoP for STUN over loopback and fails if it
   does not answer.
4. From another network: `cmux-hop-relay stun-check HOST:3479`. It prints one JSON line (`answered`, `reflexive`,
   `rtt_ms_p50`, `rtt_ms_p95`) and exits 1 unless every try was answered. The `reflexive` address must be the
   checking host's own public address.

## Turn it on

- STUN (RFD 0223): set the platform's `CLOUD_POP_STUN` to the checked PoPs, `host:3479` comma-separated
  (cmux-platform `src/server/cloud/PopStun.ts`); unset changes nothing. acpmux asks them first for its punch
  port's public address behind `ACPMUX_PUNCH_POP_STUN=1`.
- hop/1 relay (RFD 0142): set the backend Worker's `HOP_RELAY_URL` (`hop://HOST:3479`) and
  `HOP_RELAY_TICKET_SECRET` (the same value as `HOP_RELAY_SECRET`); `/v1/ice` then issues hop tickets.

Health: `curl 127.0.0.1:3480` on the box (per-leg stats). Logs: `journalctl -u cmux-hop-relay`.

## Upgrade without dropping sessions (RFD 0142 M3, opt-in)

`cmux-hop-relay.service` above restarts on upgrade, which drops every session. The slot units do not:
`cmux-hop-relay@a` and `cmux-hop-relay@b` (`cmux-hop-relay@.service`, started by `pop-start.sh`) take turns.

- Once per box, after `install.sh`: `HOP_RELAY_BIN=./cmux-hop-relay ./upgrade.sh --from-legacy`. It moves the
  PoP to slot a with one restart (the legacy unit has no handoff socket).
- Each upgrade after that: `HOP_RELAY_BIN=./cmux-hop-relay ./upgrade.sh`. The idle slot starts the new build
  with `--take-over`; it takes the UDP sockets and every session's leg state over
  `/run/cmux-hop-relay/handoff.sock`, the old slot exits 0 and is disabled, the new one is enabled.
- `./rollback.sh` hands back to the other slot's binary, which stays on disk, the same way.
- `./slot-handoff-test.sh BIN` runs the same handoff and its rollback without systemd and counts the STUN probes
  lost during each.
