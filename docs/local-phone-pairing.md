# Pairing a phone with no account

Leo, 2026-12-11: "why would you need to sign in to connect to your phone???"

## Today

A Mac serves phones only while it is signed in. `IPhoneHostService` runs `cmux-mobile-host` (hostd)
only for a signed-in account. Signed out, Settings > iPhone says "Sign in to cmux to allow iPhone
connections." hostd uses the account for two things:

1. **Finding the Mac.** hostd registers this Mac under the account and keeps a signaling socket
   to the hub. The phone, signed in to the same account, lists that account's Macs and dials one
   through the hub (`/v1/me/devices`, `/v1/ice`, the `wg-init` / `wg-resp` signals).
2. **Relaying.** TURN and the WebSocket relay are handed out per account.

The account does not decide who may use the Mac. That is pairing (`pairing.rs`): each phone proves
two Secure Enclave keys on an `auth` channel, and the Mac asks its person "Allow this iPhone?"
A stolen account token never reaches a terminal without that approval (audit B2). So signing in
buys reachability, not trust, and a phone next to the Mac does not need the hub to reach it.

## Design: a local link

The Mac offers a link on its own network that needs no account:

- **Ticket.** hostd keeps a self-signed TLS certificate and a 32-byte secret in
  `<state dir>/local-link/` (folder 0700, files 0600). It shows a ticket as a QR code:
  `cmux-pair://v1?fp=<cert SHA-256>&s=<secret>&a=<ip:port,...>&n=<Mac name>`.
  The ticket holds no account credential.
- **Transport.** The phone dials TLS to one of the ticket's addresses. It accepts only the
  certificate the ticket names: no CA and no hostname, and the handshake signatures are still
  checked against that certificate. So only that Mac can finish the handshake, and a look-alike
  on the network never sees the secret.
- **Hello.** Inside TLS the phone sends `{"v":1,"secret":..,"device":..,"name":..}`. The Mac
  compares the secret in constant time and answers `{"ok":true}`. Both sides then run the same
  `Link` (framing, channel mux, ping) a hub link runs.
- **Trust is unchanged.** The secret only reaches the `auth` channel. Device keys and the Mac's
  "Allow this iPhone?" decide, exactly as on a hub link, and a paired phone's keys pass at once
  afterwards. A new secret ("Show a new code") cuts every phone that has not paired yet.
- **Reconnecting.** The phone keeps the ticket's pin and the Mac's last addresses. It redials
  them directly, and later finds a moved Mac by Bonjour (`_cmux-link._tcp`). It reproves its
  device keys on `auth` each time.
- **With an account.** Both run side by side. A signed-in Mac also serves the local link, so a
  phone on the same network can skip the hub, and a phone away from home still uses the hub.

### What changes where

| Part | Change | State |
| --- | --- | --- |
| `cmux-mobile-link` `local.rs` | `Ticket` (URI), pinned-TLS `dial`, `Acceptor` with the hello | this PR |
| hostd `local_link.rs` | identity and secret, listener, ticket file, links served through `services::serve` with the `auth` gate | this PR |
| hostd config | `CMUX_MOBILE_LOCAL_LINK=1`; with no token, hostd needs no base URL, team or token and serves only the local link | this PR |
| Mac app | run hostd signed out with the local link on; Settings > iPhone shows the ticket QR in place of "Sign in to cmux…"; the approval prompt is unchanged | next PR |
| Phone app | "Pair with a Mac nearby": scan the QR, dial `local::dial` through `cmux-mobile-link-ffi`, keep the pin, Bonjour browse | next PR |
| `auth` v2 binding | cover the TLS exporter in the `auth` proofs, as v2 covers the WireGuard keys | next PR |

### Why not the alternatives

- **Sign the Mac in from the phone (a device grant).** This still puts an account token on the
  Mac, which is what Leo asked about.
- **A numeric code typed on the phone.** A 6-digit code needs a PAKE to resist offline guessing.
  A QR code carries a 256-bit secret plus the certificate pin, so no PAKE is needed, and
  scanning is one step.
- **WireGuard without the hub.** `wg-init` / `wg-resp` would need a local carrier anyway. TLS
  over the LAN is enough here, and it keeps the hub path untouched.
