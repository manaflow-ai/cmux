# Device hub protocol, v1

The contract between cmux apps on macOS, iOS and Android
and the device hub backend (`workers/device-hub`). It replaces pairing links for
Mac Screen. v1 shares only between devices of the same user; every record that
could later be team-scoped carries an `owner` so team sharing is an addition,
not a migration. Recovery, approval of new devices by existing ones, and
host-signed allow lists are later work.

## Pieces

- **Worker** (`workers/device-hub`): HTTP API, routes WebSockets to Durable Objects.
- **User DO** (one per user, id = user id): SQLite storage is the source of truth
  for the user's devices, permissions, relays, sessions and audit log. Every
  signed-in device keeps a WebSocket to it with the hibernation API
  (`state.acceptWebSocket`, tag = device id; pings answered with
  `setWebSocketAutoResponse` so they never wake it).
- **Session DO** (one per session): signaling for exactly two devices, admitted
  by single-use tickets. Hibernates while idle; deleted when the session ends.
- All of it deploys in Lawrence's Cloudflare account. The dev deployment is the
  `cmux-device-hub-dev` Worker on workers.dev (`workers/device-hub/DEPLOY.md`).

## Identity

- **Account**: the app's Stack Auth access token is exchanged once:
  `POST /v1/auth/stack {token}` → `{session, userId, stackUserId, projectId,
  expiresAt}`. The hub accepts tokens from the Stack projects in
  `STACK_PROJECT_IDS` (dev: cmux prod and the Stack development project used by
  DEBUG/tagged builds; production: prod only). The project is the token's
  `aud`; it must name exactly one accepted project, and the token is verified
  against that project's JWKS and issuer. `userId` is `"<projectId>:<sub>"`, so
  the same Stack user in two projects is two hub users. `session` is a
  JWT (ES256, `iss: device-hub`, `sub: userId`, 1 h). Send it as
  `Authorization: Bearer <session>` on every call.
- **Machine sign-in**: a machine the person joined to cmux (`acpmux host
  join`) keeps a cmux-platform machine credential, not their Stack token. It
  signs in with `POST /v1/auth/machine {credential, deviceId}` → `{session, ownerKind: "user", machineId, teamId,
  userId, scope: "machine", expiresAt}`. The hub asks cmux-platform (the origin
  `MACHINE_ORIGINS` names for a Stack project) `GET
  /v1/machines/credentials/self` with the credential as bearer, and trusts
  only that answer: the credential's person (`userId`, cmux-platform's
  `user_` + 20 hex of sha256 of `stack:<projectId>:<sub>`) and expiry.
  Nothing the machine says about itself names the account. The hub records
  that id beside `"<projectId>:<sub>"` at each `/v1/auth/stack`, so a person
  who never signed in to the hub has no account to join a machine to (403
  `account_not_on_hub`). The `machine` session is the one device's
  `deviceId` (every call signed by it), ends with the credential (at most
  1 h), carries no Stack token (no cmux relay), and may register that device
  and turn its sharing on or off, besides what a host session may (403
  `machine_scope` otherwise). It may not anchor the device, so the machine
  renews only by signing in again, and cmux-platform is asked every time: a
  revoked or expired credential is refused at once, and the last session
  issued for it ends within 1 h. Without `MACHINE_ORIGINS` the route is 503
  `machine_auth_unavailable`.
- **Device key**: each device has two P-256 keys in its Secure Enclave
  (CryptoKit `SecureEnclave.P256.Signing` and `.KeyAgreement`). Public keys are
  sent as base64 of the X9.63 uncompressed point (65 bytes).
- **Device-signed requests**: every device-scoped call (all calls below except
  `/v1/auth/stack`) carries
  - `X-Device-Id: <uuid>` (lowercase),
  - `X-Device-Ts: <unix seconds>` (must be within 60 s of server time),
  - `X-Device-Sig: <base64 raw r||s, 64 bytes>` = ECDSA-P256-SHA256 over the
    UTF-8 string `"<METHOD>\n<path+query>\n<ts>\n<hex sha256 of body or empty>"`.
    The last line is the lowercase hex SHA-256 of the exact body bytes, or the
    empty string when there is no body (GET, WebSocket upgrades). `path+query`
    is the request target as sent, e.g. `/v1/sessions/<sid>/ws?ticket=<jws>`.
  The server verifies with the device's registered signing key and rejects a
  repeated `(device, ts, sig)` for 120 s, where `sig` is compared in its low-S
  form (`s` and `n - s` count as the same signature, so a flipped copy of a
  captured request is a replay). Devices may send high-S signatures. Registration itself is signed with the
  key being registered. A registered id keeps its signing key: registering it
  with another key is 409 `device_key_mismatch`, and a removed id cannot be
  registered again (403 `device_removed`; the app makes a new id). Calls from an
  unknown device are 401 `bad_signature`; from a removed one, 403 `device_removed`.
- **Times**: JSON timestamps (`expiresAt`, `createdAt`, `lastSeenAt`,
  `updatedAt`, audit `ts`) are Unix milliseconds. JWT/ticket claims and
  `X-Device-Ts` are Unix seconds.

## One record per machine

Each cmux build keeps its own identity (the Keychain service `<bundle id>.device-hub`), so one Mac
running NIGHTLY and DEV is two device records, and a renewal (`device_removed`,
`device_key_mismatch`) makes a third. Leo, 2026-11-16, on Settings > Screen Sharing listing each
Mac twice: "this needs to quiet down ... stop writing so much". So registration may name the
machine and the install:

- `machineKey`: lowercase hex SHA-256 (64 characters) of `"cmux-device-hub machine v1\n"` and the
  Mac's IOPlatformUUID, uppercased (`CmuxNextDevices/DeviceIdentity+MachineKey.swift`). Every build on the Mac
  sends the same key; the hardware id never leaves the Mac.
- `appId`: the install whose identity this is (the bundle id), 1-200 characters.

The hub stores `machineId` = lowercase hex SHA-256 of
`"cmux-device-hub machine v1\n<userId>\n<machineKey>"`, so one Mac signed in to two accounts has two
unrelated ids and no listing links accounts. A device lists `machineId` and `appId` (null when it
never sent them). A registration without them (an older build) keeps what a newer one recorded.

When a record registers with both on a full account session (never a host or machine session), the hub removes that install's other records on the machine
(same `machineId`, `appId` and platform) that are offline: an install holds one identity at a
time, so those are a renewal's leftovers and are never used again. The removal is `DELETE
/v1/devices/:id` (sessions end with `device_removed:*`, permissions naming it go, audit
`device_removed` with detail `<id> <name> (replaced by <new id>)`). A record still online is kept
until a later registration finds it offline. The machine's other installs' records (NIGHTLY beside
DEV) are never removed: each build still uses its own, and removing it would make that build renew
and remove the other's in turn. Apps show the records of one `machineId` as one device
(`cmux-cloud-config` `device_list`: machine id first, the folded name for records without one).

A side copy of a build (`scripts/cmux-next/side-instance.sh`) has the bundle id
`<bundle id>.side-<NAME>-<6 hex>`, plus `-f<6 hex>` when made fresh. The hex changes with each copy's
root folder and fresh make, so each fleet run of a copy is a new bundle id with an empty Keychain and a
new device. For the match above the hub compares app ids by channel: a side copy's channel is
`<bundle id>.side-<NAME>`, any other id is its own. The next run of a copy retires the earlier runs'
offline records on that Mac; the build it was copied from and copies of another NAME stay.

## Records (User DO SQLite)

```
devices(id TEXT PK, name, platform 'macos'|'ios'|'android'|'linux'|'windows', signing_key, agreement_key,
        created_at, last_seen_at, removed_at NULL, mac_screen_shared INT 0/1,
        name_pinned INT 0/1, owner_kind, owner_id,
        mac_screen_chosen INT 0/1,              -- 1 once the switch was set on purpose
        screen_share JSON NULL,                 -- the host's own cmux.screen-share.status/1
        machine_id NULL, app_id NULL, machine NULL, kind NULL)
permissions(host_id, viewer_id, scope 'none'|'ask'|'view'|'full', updated_at,
        owner_kind, owner_id,
        PRIMARY KEY(host_id, viewer_id))         -- default when absent: 'full' (own devices)
relays(id TEXT PK, owner_kind 'user'|'team', owner_id, name, urls JSON,
        auth_mode 'shared_secret'|'static', sealed JSON {deviceId: base64},
        enabled INT, priority INT, updated_at)   -- v1 writes owner_kind 'user'
sessions(id TEXT PK, viewer_id, host_id, scope 'view'|'full',
        state 'pending'|'approved'|'live'|'ended', created_at, started_at,
        ended_at, end_reason, path 'direct'|'relay'|NULL, owner_kind, owner_id)
audit(id TEXT PK, ts, event, viewer_id, host_id, device_id, scope,
        session_id, detail, duration_s, owner_kind, owner_id)
```
Every table carries `owner_kind 'user'|'team'` and `owner_id`; v1 writes
`'user'` and the hub user id. Columns added after the first deploy are added
in place when an existing User DO starts, and its rows are backfilled with the
user id. `audit.device_id` is the device a `device_added`/`device_removed`
entry is about.
Audit events: `shared`, `unshared`, `requested`, `approved`, `denied`,
`started`, `ended`, `permission_changed`, `device_added`, `device_removed`.
Audit holds metadata only: never screen content, keystrokes or clipboard.
Audit rows are never deleted or hidden: removing a device keeps every row that
names it, and the device row itself stays (with `removed_at`), so entries
carry its last known name in `viewerName`/`hostName`/`deviceName` even after
it leaves `GET /v1/devices`.
Relay changes are not audited. The User DO also keeps a `replay_msg(device_id,
digest, expires_at)` table (digest = ts and low-S signature) for the 120 s
replay cache.

JSON shapes: a device is `{id, name, platform, signingKey, agreementKey,
createdAt, lastSeenAt, macScreenShared, machineId, appId, kind, online}`; an ICE server is
`{urls:[…], username?, credential?}`; an audit entry is `{id, ts, event,
viewerId, hostId, deviceId, viewerName, hostName, deviceName, scope, sessionId,
detail, durationS}` (`detail` carries the
end reason, the decision, or `old->new` for a permission change).

### Mobile viewers

Phones and tablets register with `platform` set to `android` or `ios`. They use
the same account session, signed device requests, permission scopes and session
tickets as desktop viewers. They cannot enable screen hosting or anchor their
device keys for host renewal. Both requests return 403 `not_host`. Re-registering
a device id across the host and viewer-only platform groups returns 400
`bad_request`. Use a new device id to keep the host's sharing state separate.

### Device kind

`kind` says what the device is, so the apps draw its icon: one of the wire
names of `cmux-tui/crates/cmux-device-kind` (`macbook`, `mac-mini`, `imac`,
`mac-studio`, `mac-pro`, `linux-desktop`, `linux-server`, `cloud`, `iphone`,
`ipad`, `generic`). A Mac sends what its cmux-tui daemon reads of its hardware
model; an iPhone or iPad sends its own. The hub keeps any lowercase
`word(-word)*` name of at most 32 characters, so a newer app's kind needs no hub
change; any other string is no kind (the registration still succeeds), and a
`kind` that is not a string is 400 `bad_request`. A registration without a kind
keeps the stored one, so nothing clears a kind once set. An app that does not
know a kind, and every device with no kind (an older app, a row from before the
column), draws the icon it drew before.

## HTTP API (all JSON)

| Method, path | Body | Result | Notes |
|---|---|---|---|
| `GET /v1/health` | | `{ok, service, protocol, time}` | No auth. |
| `POST /v1/auth/stack` | `{token}` | `{session, userId, expiresAt}` | Verifies the Stack Auth token (JWKS). The session carries the Stack token sealed (AES-GCM, key derived from the session key) for the cmux relay check, and ends no later than that token (at most 1 h). A session from before this (no sealed token) still works but never gets the cmux relay; one whose token does not open is refused with 401 `unauthorized`. |
| `POST /v1/auth/machine` | `{credential, deviceId}` | `{session, userId, scope, ownerKind, machineId, teamId, expiresAt}` | A joined machine's sign-in (Identity, Machine sign-in): cmux-platform names the person; the `machine` session sets up and serves only `deviceId`. 401 when cmux-platform does not accept the credential or it expired, 403 `machine_no_person` or `account_not_on_hub`, 503 `machine_auth_unavailable`. |
| `GET /v1/me` | | `{userId, plan: 'free'\|'paid', device}` | `plan` is `paid` when cmux billing says the cmux relay is included (see Plans); `free` otherwise, including when the lookup fails. Needs a registered device. |
| `POST /v1/devices` | `{id, name, platform, signingKey, agreementKey, kind?, shareByJoin?, machine?, machineKey?, appId?}` | `{device}` | Registers or updates this device. `kind` is stored when given and a registration without it keeps the stored kind. `shareByJoin`/machine fields follow the machine-session rules above. |
| `GET /v1/devices` | | `{devices:[…]}` | Not removed devices, with `online` from open sockets and `screenShare` (the host's last report, or null). |
| `PATCH /v1/devices/:id` | `{name}` | `{device}` | Any of the user's devices. |
| `DELETE /v1/devices/:id` | | `{}` | Removes the device; ends its sessions; pushes revocations. Deletes every permission that names it, as host or as viewer, and pushes `permissions.changed` for each host that listed it. |
| `PUT /v1/devices/:id/mac-screen` | `{shared, agent?: {session, device?}}` | `{device}` | Only device `:id` itself may change its own sharing. Marks the switch as set on purpose, so a join never changes it again. `agent` names the owner's agent session that asked, under the account's `agentsMayShare`; the `shared`/`unshared` audit row's `detail` then reads `agent <session> on <device>`. |
| `PUT /v1/devices/:id/screen-share` | `{state, missing, holder?, session, osVersion?, checkedAtMs, detail?}` | `{device}` | A Mac or Linux host's own screen sharing status, `cmux.screen-share.status/1` (acpmux `screen_share.rs`): `state` `granted`, `needs_grant` (with `missing`: `screen_recording`, `accessibility`), `not_installed`, `unsupported`; `session` `this_user`, `other_user`, `nobody`, `unknown`. Only device `:id` itself, from any of its sessions (host and machine included); other fields are dropped, a value outside the schema is 400. Pushes `devices.changed` when it changed. Each row reads its one line from it. |
| `POST /v1/devices/:id/sign-out` | | `{}` | Only device `:id` itself (403 `not_host` otherwise). Ends its sessions at once with reason `signed_out`, closes its User DO socket (code 4003), lists it offline at once and pushes `devices.changed` to the other devices. The device stays registered. Call it before dropping the account session. |
| `GET /v1/permissions?host=:id` | | `{permissions:[{viewerId, scope}]}` | One entry per other device; absent rows read `full` (every device here is the same account's). |
| `PUT /v1/permissions/:hostId/:viewerId` | `{scope}` | `{permission:{hostId, viewerId, scope, previous, updatedAt}}` | Only device `:hostId` itself (403 `not_host` otherwise). A viewer raises its access only by requesting a session; the host's `always` decision stores the permission. Lowering a scope revokes sessions that exceed it: `none` ends every open session of the pair, `view` ends `full` ones; `ask` and `full` end none. |
| `POST /v1/sessions` | `{hostId, scope}` | `{session:{id, state, scope}}` | From the viewer. See flow. |
| `POST /v1/sessions/:id/decision` | `{decision:'deny'\|'once'\|'always', scope}` | `{session}` | From the host device only. `scope` defaults to the requested one and may lower `full` to `view`, never raise it (400). `always` stores the permission. Requests expire after 5 min: the server ends them (`session.revoked`, reason `expired`) without waiting for a decision. If setting up the approved session fails, it ends with `approve_failed` and the call returns 500. |
| `POST /v1/sessions/:id/end` | `{reason}` | `{}` | Either side; idempotent. Pushes `session.revoked`. Without `reason`: `host_stopped` from the host, `viewer_disconnected` from the viewer. |
| `POST /v1/sessions/:id/reattach` | `{}` | `{session, ticket}` | Viewer only. Re-admits the original viewer/host pair while `approved`/`live`, with the stored scope capped by current permission; returns a 30 s viewer ticket and pushes matching 30 s tickets to both devices. It cannot revive an ended session or broaden access. |
| `POST /v1/sessions/:id/ice` | | `{ice:[…]}` | Fresh cmux relay credentials while `approved`/`live` (checked against cmux billing on every call; else `[]`); otherwise 409 `session_not_active`. |
| `GET /v1/relays` | | `{relays:[…]}` | Each relay carries `sealed: {<this device id>: blob}` or `{}`. |
| `PUT /v1/relays/:id` | `{name, urls, authMode, sealed, enabled, priority}` | `{relay}` | `sealed`: `{deviceId: base64}` for every device. |
| `DELETE /v1/relays/:id` | | `{}` | |
| `GET /v1/settings` | | `{settings:{agentsMayShare, updatedAt, updatedBy}}` | The account's settings, one value each per user (User DO `meta`). `agentsMayShare` ("My agents can turn screen sharing and control on my machines") is false until a person turns it on. A host session may read it. |
| `PUT /v1/settings` | `{agentsMayShare}` | `{settings}` | A full session only (a host session gets 403 `host_scope`): the app writes it after the person's click in Settings or on its dialog. A change audits `agents_allowed` or `agents_disallowed` with `deviceId` and pushes `settings.changed` to every device. |
| `GET /v1/audit?limit=&before=&device=` | | `{entries:[…]}` | The whole account's log, newest first. `limit` 1-200 (default 50); `before` = `ts` (ms), exclusive; `device` keeps entries whose `viewerId` or `hostId` is that device (sessions, permissions, sharing) plus every `device_added`/`device_removed`/`agents_allowed`/`agents_disallowed` entry, so each device's History shows the account's devices coming and going (`deviceId` says which). |
| `POST /v1/audit/remote-commands` | `{action, verb, command?, result, code?, viewerMachine?}` | `{ok:true}` | A machine records a terminal it opened for another of the account's machines (Screen Sharing's Open Terminal and Run Command, New Workspace from another Mac): acpmux on that machine reads each terminal-opening request on the session circuit (`session_audit.rs`) and posts one entry. `action` is `command` (with `command`, at most 1024 characters, required) or `terminal_opened` (no `command`); `verb` is the daemon verb (`create-workspace`, `create-terminal`, `new-tab`, `new-pane`, `new-pane-right`, `new-row`, `split`); `result` is `ok`, `error` (with the daemon's `code`), `no_reply` (the circuit ended first) or `sent` (a request with no id); `viewerMachine` is the asking machine's name as the host's book lists it (at most 128). The caller is the entry's `hostId`, always: no device writes an entry about another device's terminals. `viewerId` is the one other listed device with that name, else null. Audits `remote_command` with `scope: "full"` and `detail` the JSON `{action, verb, command?, result, code?, by?}`. A host or machine session may post it. Keys typed into a terminal later are not recorded. |

Errors: `{error:{code, message}}` with HTTP 400/401/403/404/409/429.
Codes: `bad_request`, `unauthorized` (missing/expired hub session),
`not_found`, `bad_signature`, `stale_timestamp`, `replay`, `device_removed`,
`device_key_mismatch`, `not_shared`, `permission_none`,
`scope_exceeds_permission` (no longer sent: hubs before 2026-10-20 refused a
scope above `view` with it; apps still read it as View Only), `host_offline`, `not_host`, `session_not_pending`,
`session_not_active`, `ticket_invalid`, `role_taken`, `rate_limited` (reserved;
v1 does not rate-limit yet), `internal` (500).

## WebSocket: User DO

`GET /v1/user/ws` (upgrade), with the account and device headers. One socket per
device (a new one replaces the old, which is closed with code 4000; a removed
device's socket is closed with 4001, a signed-out one's with 4003). `online`
counts only open sockets: one the server has closed counts as offline at once,
before the client answers the close frame. A socket the device has sent
nothing on for 75 s (two missed pings plus 15 s; neither a ping nor any other
frame) also counts as offline: a device that dropped without closing its
socket (sleep, lost network, a killed app) is closed with code 4004 and a
reason saying how long it was silent, `devices.changed` goes to the other
devices, and its offline grace (Session flow, 8) counts from when it was last
heard. 4004 is not terminal: the app reconnects.
Connecting pushes `devices.changed` to every device, the connecting one
included (its own entry is now `online`); disconnecting pushes it to the
others. Server → device messages:

```
{type:'devices.changed'}                       // refetch GET /v1/devices
{type:'permissions.changed', hostId}
{type:'relays.changed'}
{type:'settings.changed'}                      // refetch GET /v1/settings
{type:'session.request', session:{id, viewerId, viewerName, viewerKeyFingerprint, scope}}   // to the host
{type:'session.ticket', sessionId, ticket, signalURL, ice:[…], peer:{id, name, signingKey}, role, scope, ownerKind:'user'}
{type:'session.denied', sessionId}             // to the viewer
{type:'session.revoked', sessionId, reason, step?}    // to both; end at once (step: approve_failed's part)
{type:'session.ended', sessionId, reason}
```
Device → server: `{type:'ping'}` (auto-response `{type:'pong'}`), every 30 s.
The auto-response matches bytes exactly: send the text frame `{"type":"ping"}`, no
spaces; the reply is `{"type":"pong"}`. Other device frames are ignored, but
count as a sign of life.
`viewerKeyFingerprint` is the lowercase hex SHA-256 of the viewer's 65-byte
signing key. Pushes reach only connected devices; there is no backlog, so a
device refetches state after it reconnects: its devices, relays, its own
permission list, and every other device's permission list it shows (its access
to each host), so a change made while it was away never leaves an old value.

## Build spaces

A tagged dev build of the Mac app, of its cmux Remote and of the iPhone app sends
`X-Cmux-Build-Space: dev:<slug>` (its tag's slug) on every request and socket upgrade, as it does to
cloud-api and cmux-mobile-api; NIGHTLY, release, TestFlight and App Store builds send nothing (the
default space). Every DEV Mac and Debug iPhone of every tag uses the one dev hub, so each space is
its own set of devices: the User DO of a dev space is named `dev:<slug>|<userId>`, and the default
space keeps the bare `<userId>` every object had before. A tag's phone lists and reaches only that
tag's Macs; NIGHTLY's and other tags' Macs of the same account are not devices of its space (a
session asked for one is `404 not_found`).

- The value must match `^dev:[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$` and not be `dev:default`, else
  `400 build_space.invalid` (never read as the default space). Only a hub whose `ENVIRONMENT` is
  `dev`, `test` or `local` serves dev spaces; production (`ENVIRONMENT=production`), and a hub with
  no or another `ENVIRONMENT`, refuses every one with `403 build_space.not_allowed`, before auth.
- A hub session carries its space (`bsp`, absent for the default space). A request whose header
  names another space than its session's is `401 unauthorized`, so the app signs in again with its
  own header. Device renewal (`POST /v1/auth/device`) reaches the User DO of the request's space,
  the only one that knows the device's anchor: the app tells cmux Remote the space it anchored in
  (`hub.anchored` `build_space`). The cmux Remote (dev) that DEV builds pin predates build spaces
  and would renew in the default space, so in a dev space the Mac app serves this Mac with its own
  hub (its own device, which names the space on every call and its socket) and signs cmux Remote's
  worker out (`hub.signed_out`); only the default space uses cmux Remote's device.
- The user id is the same in every space (`<projectId>:<sub>`); only the objects are apart.
- A machine sign-in (`POST /v1/auth/machine`) names no build: the acpmux daemon's and `cmux-rd
  linux-host`'s devices are default-space devices, and a dev-space Mac app does not adopt the
  daemon's device (ShareHostDevice).

## Permissions are per Mac

A Mac gets a new device id for each tagged build of the app (its own bundle id, so its own
Keychain items) and whenever its identity renews (`device_removed`, `device_key_mismatch`). The
host's answer is about the Mac, so permission(host, viewer) reads the newest permission row
(`updated_at`, which a store keeps strictly increasing) between any live device of the host's
Mac and any live device of the viewer's Mac: the devices with the same `machine` and platform.
A device that named no `machine` is its own Mac. A store (an `always` decision or `PUT
/v1/permissions`) writes the scope for every pair of live devices of the two Macs, so removing
one device, which deletes every row that names it, never brings back an older answer held by a
sibling. Lowering a permission ends the sessions above it between any devices of the two Macs,
and `permissions.changed` goes out for every device of the host's Mac. A Mac whose every device
that held the answer is gone is back to `ask`.

## Session flow

1. Viewer `POST /v1/sessions {hostId, scope}`. Server checks: host not removed,
   host `mac_screen_shared`, permission(host, viewer):
   - `none` → 403 `permission_none`, with no prompt;
   - `view`/`full` (covering the scope) → approved at once;
   - absent → `full`: every device in a User DO is signed in to that one
     account, so it is the person reaching their own machine, approved at
     once with no prompt on the host (Leo, 2026-11-16). A stored scope always
     wins over this default;
   - `ask`, or a scope above the permission (`view` asking for
     `full`: the app's Ask for Access) → `pending`; push `session.request` to
     the host device, whose prompt names the requested scope. Its decision
     works as under `ask`: `once` grants the session only, `always` stores the
     chosen scope, `deny` leaves the permission as it was.
   Host not connected → 409 `host_offline`. Audit `requested`.
2. Host answers with `/decision`. `deny` → audit `denied`, push
   `session.denied` to the viewer. `once`/`always` → audit `approved`
   (`always` upserts the permission with the chosen scope).
3. On approval the server creates the Session DO and pushes `session.ticket`
   to both devices. Ticket = compact JWS (ES256, server key) with payload
   `{sid, role:'viewer'|'host', dev, peer, peerKey, scope, iat, exp: iat+60, jti}`.
   The push also says `ownerKind: 'user'`: both devices are this one account's,
   as the hub authenticated them. A host serves such a session without its own
   consent sheet; a ticket without it (an older hub), or a later team or shared
   owner, still goes through the host's consent. Every Mac host (the app, cmux
   Remote with the app quit, the acpmux share host) serves it with no local
   consent read, and no consent change stops it. A Linux desktop enabled
   `--view-only` serves its control ticket view only rather than ending it. A
   host that refuses a ticket on its consent ends it `consent_required`.
   `signalURL` = `wss://<host>/v1/sessions/<sid>/ws` (`<host>` is the Worker's
   public origin: env `PUBLIC_BASE_URL`, else the request's). `ice` = cmux relay
   credentials if cmux billing includes the relay for the user right now
   (TURN, minted per session, TTL 1 h: the hub gets them from cmux-platform's
   one TURN minter, with its own mint as the fallback until that is removed;
   workers/device-hub/DEPLOY.md), else `[]`; the app adds the
   user's own relays.
4. Each device opens `signalURL?ticket=<jws>` with its device headers (no
   `Authorization`; the ticket admits it). The User DO passes both devices'
   signing keys to the Session DO when it creates it, so the Session DO
   verifies the JWS, `exp`, `sid`, `dev` = `X-Device-Id` = the role's device,
   the device signature, and burns `jti` (SQLite). At most one socket per role.
   A reattach ticket additionally carries `reattach:true`, expires after 30 s,
   and may replace an existing socket only for the same device.
   Failures, before the upgrade: 401 `ticket_invalid` (bad, expired or other
   session), 403 `ticket_invalid` (other device), 401 `bad_signature` /
   `stale_timestamp`, 401 `replay` (used `jti`), 409 `role_taken`, 404
   `session_not_active` (ended or unknown session).
5. Signaling messages are relayed verbatim between the two roles:
   `{type:'offer'|'answer', sdp, fpSig}`, `{type:'candidate', …}`, `{type:'bye'}`,
   and from the host only `{type:'transport', transport}` (below).
   Text frames up to 64 KiB; other types are dropped. Frames sent before the
   peer connects are queued (up to 256) and delivered when it does. Either
   device may send `{type:'path', path:'direct'|'relay'}` once the media path
   is known; it is not relayed and is stored as `sessions.path` (NULL until
   reported).
   A host that serves only `cmux.rd/1` viewers (the Mac's background daemon,
   a Linux desktop) answers a WebRTC offer with
   `{type:'transport', transport:'cmux.rd/1'}` instead of `bye`, then waits
   up to 15 s for an rd offer; a viewer that knows the frame reattaches and
   offers rd/1, and an older one gets the old failed end after the wait.
   `fpSig` = base64 raw ECDSA over `"<sid>|<role>|<fingerprint>"`, where
   `fingerprint` is the value of the SDP's `a=fingerprint:` line (all of them,
   joined with `,`, in order) and `role` is the sender's. The receiver
   verifies it with `peerKey` from its own ticket (and the peer's role) and
   aborts on mismatch. Candidates are `{type:'candidate', candidate, sdpMid,
   sdpMLineIndex}`.
6. When both are connected the Session DO marks the session `live` (audit
   `started`). A signaling socket that closes or fails ends signaling for that
   side only, never the session: the peer connection may still be up, and the
   other side's socket stays open and gets
   `{type:'peer-left', role, reason}` (`role` is the side that left; `reason`
   is `closed <code>[: <reason>]` or `error: <why>`), so a side still setting
   up can stop waiting. It is sent once per socket, never relayed from a
   device, and not sent once the session has ended. A session ends on `bye`, `/end`,
   revocation (7) or the offline grace (8); then the Session DO closes both
   sockets and deletes its storage. A `bye` is provisional for 3 s: if an
   authoritative end follows (a client often sends `bye` and then `/end`), its
   reason wins; otherwise the session ends with reason `bye` (audit `ended`
   with duration, push `session.ended` to both).
   When a live stream loses its media path, the viewer closes its signaling
   socket without `bye`, calls `POST /v1/sessions/:id/reattach` after the
   1/2/4/8/16/30 s backoff, and uses the returned viewer ticket. The hub also
   pushes the matching host ticket, so the Mac can serve the same session
   again. This path checks the original viewer device, host device, saved
   scope, current permission, sharing switch and host online state; its tickets
   expire after 30 s.
7. Revocation: removing a device, lowering a permission, turning sharing off,
   signing out, or ending from either side pushes `session.revoked` to both
   devices, closes the signaling sockets with code 4002 and audits `ended`
   with the same reason; the
   host closes the peer connection at once; `/ice` stops renewing. Pending
   requests are ended the same way.
8. Offline devices: when a device's last User DO socket closes, errors or
   goes silent (75 s with no frame) while it has open sessions, the server
   waits 120 s from when it was last heard: a drop can start up to one ping
   (30 s) after the last frame, and a screen share comes back by itself after
   a 60 s drop with time to reconnect. If it has not reconnected by
   then, every session where it is viewer or host ends: audit `ended` with
   reason `peer_offline`, push `session.ended` (reason `peer_offline`) to both
   devices, and the Session DO closes its sockets. A socket replaced by a new
   one from the same device does not count as offline.

**End reasons.** The first authoritative reason wins. A signaling socket
close never ends a session, and a `bye` that arrives just before an
authoritative end does not replace its reason. The same string is pushed in `session.revoked` /
`session.ended` and stored as the audit `ended` entry's `detail`:

| Reason | Cause | Push |
|---|---|---|
| `permission_revoked` | the host lowered the viewer's permission | `session.revoked` |
| `device_removed:viewer` | the viewer device was removed | `session.revoked` |
| `device_removed:host` | the host device was removed | `session.revoked` |
| `sharing_off` | the host turned Mac Screen sharing off | `session.revoked` |
| `signed_out` | a device called `/v1/devices/:id/sign-out` | `session.revoked` |
| `host_stopped` | the host called `/end` without a reason | `session.revoked` |
| `viewer_disconnected` | the viewer called `/end` without a reason | `session.revoked` |
| any other string | the `reason` given to `/end` (≤100 chars) | `session.revoked` |
| `expired` | a pending request was not decided within 5 min | `session.revoked` |
| `peer_offline` | a device went offline (socket closed, or silent for 75 s) and was not back 120 s after it was last heard | `session.ended` |
| `bye` | a device sent `bye` and no authoritative reason followed within 3 s | `session.ended` |
| `approve_failed` | the server could not set up the approved session; the push adds `step`, the part that threw: `init` (the Session DO), `entitlement` (the billing read), `relay` (the relay credentials), `tickets`, or `unknown` | `session.revoked` |

A denied request ends with `session.denied`, not a reason.

The host enforces the scope: in a `view` session it ignores all input.

## Relays

User-owned relay list (team-owned later). Secrets never reach the server in
readable form: the configuring device seals the relay secret (shared secret,
or username + password) for every registered device with HPKE
(P-256, HKDF-SHA256, AES-GCM) to that device's `agreementKey`. Each device
opens its own blob and keeps it in the Keychain. A blob is base64 of HPKE
base mode (`P256_SHA256_AES_GCM_256`): the 65-byte encapsulated key, then the
ciphertext; the HPKE info is `cmux-device-hub relay v1 <relay id>`; the
plaintext is `{"mode":"shared_secret","secret":…}` or
`{"mode":"static","username":…,"password":…}`. Relays are used lowest
`priority` first. Shared-secret mode mints
`username = "<expiry>:<device-name>"`, `credential = base64(HMAC-SHA1(secret,
username))`, expiry 6 h, renewed before it ends. Both sides use the relays.
Free plan: direct, the user's own relays, and the host's tailnet/WireGuard
addresses as candidates; the cmux relay only on paid plans.

Plans: the hub keeps no plan list. For each ticket and each `/ice` call it
asks the cmux web backend of the user's Stack project (env `BILLING_ORIGINS`,
`<stackProjectId>=<origin>` pairs) for `GET /api/billing/plan` with the user's
own Stack access token (`x-stack-auth`). The answer must be authenticated and
about the same user. The cmux relay is included for `subscriptionPlanId` `pro`
or `max`, or `teamPlanId` `team` (the user's billing team, as cmux billing
resolves it). Go, Free, a non-200, a timeout (5 s) or any other answer gives
`ice: []`. There is no cache, so a lapsed subscription loses the relay on its
next ticket or refresh; ICE already handed out lasts its 1 h TTL.
