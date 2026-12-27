# Cloud carrier

Leo, 2026-11-06:

> Wait, but isn't this kind of stupid? Like, still? How do you PROPERLY do this?

> Like there's obviously one clear and obvious design. [...] just, yeah, just throw away the stuff we don't want.
> [...] Like be willing to rewrite, rework, remove, cut, cut, cut.

NEXT reaches a Cloud machine one way: an end-to-end Noise session between the device (a Mac or a phone)
and the machine's session daemon, through a relay that only forwards bytes. Chat, files, secrets and
auth all go over it. Nothing else reaches the machine.

## How it works

1. **The machine connects out.** At boot, the session host (`cmux-host`) asks cmux-platform for a
   Register ticket with its install token (`POST /v1/cloud/machines/{id}/carrier`). It then registers its
   daemon on the machine's slot in the relay (`workers/cmux-remote-relay` in cmux-platform). That Register is the
   readiness event, and nobody polls for it. After a pause, the machine registers again on resume.
2. **The device connects out.** The device asks the same route for a Connect ticket and a carrier grant,
   then connects to the slot. If the machine isn't registered yet, the slot holds the connect (`Parked`)
   and pairs the two as soon as the machine registers. A client says it understands `Parked` in its
   Connect; an older client is never sent the frame, since an unknown control frame ends its connection. If the machine is paused, the route starts it.
3. **One Noise session, end to end.** The two sides run `Noise_XX_25519_ChaChaPoly_BLAKE2s` (the `snow`
   library, `cmux-remote/src/crypto.rs`).
   - The device pins the daemon's static key from the machine record.
   - The daemon admits the device on a carrier grant: an Ed25519 JWS (`cmux-carrier+jwt`) that names the
     machine, the team, the person, the services and the SHA-256 of the device's Noise key. The daemon
     verifies it locally against the platform keyset. It refuses the grant unless all of these hold:
     - `aud` is the daemon's own bound machine id and `team` is its team, so a grant for one machine
       can't open another;
     - `nk` matches the key that just finished the handshake;
     - its `jti` hasn't been seen.
   - Every connect and every reconnect fetches a fresh grant. When the platform can't mint one, a session
     that is already up resumes on its resume lease, because resume needs no grant. A new session waits,
     with backoff, until the connect deadline.
   - The relay only ever sees ciphertext.
4. **Everything rides the session** as cmux-remote services:
   - chat and terminals on `MuxControl`;
   - files and folder copy on `WorkspaceRpc` and the `Bulk` lane;
   - SSH on `TcpTunnel`.
5. **Secrets are sealed to the machine.** The device seals each secret, and each harness login, to the
   daemon's static X25519 key with HPKE (RFC 9180, `DHKEM(X25519)`/`HKDF-SHA256`/`ChaCha20Poly1305`, the
   `hpke` crate). Only the machine can open them. They ride the session as a `secrets-v1` request, and
   the machine writes them to a 0600 file. A sealed secret can also wait on the platform for a machine
   the device isn't connected to, and the platform still can't read it.
6. **One deadline.** A connect gets 180 s from send, with full-jitter reconnect inside it. When it fails,
   the error names the step it didn't get past. Once up, the session's resume lease carries it across a
   network change or a pause.

## The first connect starts during the create

Leo, 2026-11-07: "im sure we can keep getting smarter... fewer hops, etc?"

A chat start doesn't wait for a separate carrier ask after the create (cmuxterm-hq#7415, lens item K2).

1. **The create carries the device's key.** The `/v1/ops` request for `cloud.machine.create` has an
   optional top-level `carrier: {noise_key}`, the device's Noise static public key (base64url, 32 bytes),
   beside `op` and `params`.
2. **The create answers with the carrier.** When the create names its machine, including a spare it
   claimed, the answer has `carrier: {relay, slot, ticket, expires_at, grant, daemon_key?}` beside
   `value`. That is the same answer `POST /carrier` gives the same person, issued by the same code
   (`issueCarrier`, CarrierRoute.ts) with the same checks. It sits outside the op, so it is never stored
   or replayed, and a retried create gets fresh credentials. If it can't be issued, the create's answer
   is unchanged and the device falls back to `POST /carrier`.
3. **The device dials at once.** The app hands the answer to the dial: `cmux carrier dial --answer-fd N`
   (with 0, the answer is stdin's first line and the stream follows it), or the line
   `{"carrier_answer":{…}}` on `cmux carrier serve`'s stdin for its next connection. The first attempt
   connects to the relay with that ticket and grant without asking the platform, and the relay parks it
   until the machine registers.
4. **The pin comes while parked.** A fresh create has no `daemon_key` yet, because the bind stores it.
   A claimed spare usually has one. Without the key, the dial opens the parked link and, at the same
   time, makes one ticket-only `POST /carrier` for it. If that ask landed before the bind, the dial asks
   once more when the link is allocated: the daemon registers only after its bind, so the key is stored
   by then. The handshake always waits for the key and never runs unpinned. Reconnects ask for fresh
   credentials as before.

**Follow-up, not built: no ask for the key at all.** At bind, the platform signs
`{machine, daemon_noise_key}` with its keyset. The daemon presents that statement in its relay Register,
the relay passes it to the waiting device in `Allocated`, and the device checks it against the platform
keyset before it pins the key. A fresh create's first connect then makes no platform call after the
create.

## What was deleted

These are NEXT paths only. Classic `web/` and `/api` are untouched.

- **The plaintext chat relay:** `MachineRelay` and `/chat` in cmux-platform, `cmux-host/src/cloud/relay.rs`,
  `CloudRelayChat.swift` and `CloudStartSession+RelayChat.swift`.
- **The login copy over Freestyle exec,** the terminal-typing secrets receiver, and `machine-io`'s part in
  both.
- **The native link and its fallback:** the nested WireGuard route (`link/native_*`, `link/mesh_cloud.rs`,
  the Cloud mesh in `cmux-wg`), the per-device mesh access list,
  `CloudNativeFirstLauncher`, and the plain `cmux link` route.
- **The waits the old paths needed:** `ConnectWait.ts`, the receiver's policy reads, and the 180 s link
  wait with its redial loop.

## Where the pieces are

| Piece | Code |
|---|---|
| Relay slot and circuit | `workers/cmux-remote-relay` in cmux-platform |
| Tickets, grants, slot ids, relay deploy | cmux-platform `src/server/cloud/Carrier*.ts`, `.github/workflows/carrier-relay.yml` |
| Session, lanes, resume | `cmux-tui/crates/cmux-remote` |
| Grant check on the machine | `cmux-remote` (the `Grant` client auth mode) and `cmux-link` (the keyset) |
| Device side | `cmux carrier dial --machine <id>`, the stdio bridge the Cloud app server spawns (`first-party-apps/cloud/server/src/link/dial.rs`), and `cmux carrier serve` behind a Unix socket |
| Carrier in the create answer | cmux-platform `src/server/cloud/Ops.ts` (`createCarrier`), `src/api/CloudOps.ts` |

## Proof

The start matrix (`cmuxterm-hq` `goals/cloud-start-matrix.md`) has a carrier row that runs create, then
the first reply, then a pause and resume, then a second reply. It fails if any step used a route other
than the carrier.
