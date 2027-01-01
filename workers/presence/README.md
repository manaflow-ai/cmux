# cmux-presence

Realtime device presence and connectivity invalidation service. One
`TeamPresence` Durable Object per team owns presence, and one separately named
object per verified user owns revision-only connectivity invalidations. Hosts
announce heartbeats; clients subscribe to explicit online/offline transitions.
Design, decision memo, and client integration: `docs/presence-service.md`.

## API

All `/v1` routes require `Authorization: Bearer <Stack access token>` and
accept optional team scoping via `X-Cmux-Team-Id` or `?teamId=` (must be a
team the caller belongs to; defaults to the selected team, then the
solo-account user id).

| Route | Method | Purpose |
| --- | --- | --- |
| `/healthz` | GET | liveness (no auth) |
| `/v1/presence/heartbeat` | POST | announce an app instance; `{deviceId, platform, tag?, displayName?, capabilities?, stopping?}`; `stopping: true` is a clean-shutdown goodbye. Also mirrored into the caller's own device room (best-effort) |
| `/v1/presence/snapshot` | GET | one-shot presence map |
| `/v1/presence/subscribe` | GET | WebSocket upgrade or SSE stream: `snapshot` first, then `online` / `offline` / `seen` events. Team-scoped by default; `?scope=account` streams only the verified user's own devices, whatever team each selected (macOS My Devices) |
| `/v1/connectivity/subscribe` | GET | quiet WebSocket isolated by the verified Stack user; carries only route-revision invalidations |
| `/v1/connectivity/invalidate` | POST | backend-only publication of `{revision}` to every connected Mac and iPhone for the verified Stack user |
| `/v1/sync/vms` | POST | backend-only Cloud machine list publication `{teamId, ops}`; no user bearer, authenticated by `X-Cmux-Vms-Publisher-Secret` only; the team DO applies the ops and broadcasts `vms` sync deltas |
| `/v1/control/socket` | GET | account control-plane WebSocket (`AccountControlPlane` DO, one per verified Stack user): revisioned `directory` / `hint_update` / `relay_passes` / `snapshot_complete` facts per the frozen `schemas/control-plane/` contract |
| `/releases/v1/socket?feed=<id>` | GET | **public, no auth.** Release push WebSocket (`ReleaseFeed` DO, one per allowlisted feed id: `nightly-next`, `tip`, `nightly-next-legacy`): `{"type":"release","feed","build","version","at"}` on connect and on every new build; `ping` is answered `pong` |
| `/releases/v1/poke?feed=<id>` | POST | **public, no auth.** Re-read that feed's public appcast (at most once per 10 s per feed; later pokes coalesce into one alarm read) and answer `202 {"build":N}`. Publishers call it after a feed write; a minute cron pokes every feed as the self-heal |
| `/releases/v1/latest?feed=<id>` | GET | **public, no auth.** The current release frame |

The heartbeat response returns `heartbeatIntervalMs` (15s) and
`offlineTimeoutMs` (45s); hosts should follow the returned cadence rather than
hardcoding it. An instance that misses heartbeats for the timeout window is
flipped offline by the Durable Object alarm with `reason: "timeout"`.

Every server boundary reduces Iroh routes to the EndpointID plus an exact
managed relay URL. Direct addresses and private-network hints remain on the
device or move endpoint-to-endpoint after admission. Existing LAN, Tailscale,
and custom-network route bodies pass through unchanged for compatibility.

Presence still sends the full sanitized route body in `online`, `routes`, and
snapshot frames. Current iOS clients write that body into their paired-Mac store
and reconnect without a registry round trip. Replacing it with a routes-changed
signal requires a new client protocol plus an authenticated fetch or local
rendezvous path, so that protocol change is intentionally separate.

Devices are owner-bound, mirroring the registry route: the first authenticated
user to announce a `deviceId` owns it, and a heartbeat for that device from a
different team member is rejected with `403 device_owner_mismatch`, so a
co-member cannot forge another member's device online or goodbye it offline.

Connectivity invalidation is separate from team presence because Iroh routes
belong to the personal Stack account even when two devices select different
teams. The worker derives a dedicated Durable Object id from the verified user
id, pins that same id in every socket attachment, and accepts only one bounded
wire shape: `{type:"connectivity.invalidate", protocolVersion:1, revision, at}`.
No route, binding, endpoint, or path data crosses this channel. Mac and iPhone
use the revision only to fetch and atomically install the complete
`/api/connectivity/v2/sync` snapshot. Delivery is best-effort, so sleeping
devices and reordered frames affect refresh latency rather than correctness.
Publication also requires the server-only
`X-Cmux-Connectivity-Publisher-Secret`, matched against the Worker's
`CONNECTIVITY_INVALIDATION_SECRET`; a native client access token cannot forge
a revision.

The `vms` sync collection is the realtime Cloud machine list. Postgres stays
the source of truth: the web backend publishes every list-relevant row write
(status, name, slug, address, creator) and, after each `GET /api/vm` read, a
full `replace` of the visible list, so the per-team DO converges without a
backfill job. Every op carries the row's `updated_at` as `sourceUpdatedAtMs`;
the DO rejects an op older than what it stores and tombstones list-missing ids
at the list's observation time, so out-of-order publishers converge on the
newest row. Unchanged republishes mint no rev. Macs subscribe with the
existing `sync.hello` (collection `vms`) on `/v1/presence/subscribe`, scoped
to the same team the list route uses (`ownerTeamId`: the billing team, or the
user id for a personal account). The publisher is service-to-service only
(cron writers hold no user token): the Worker secret `VMS_PUBLISHER_SECRET`
must equal the web server's `CMUX_PRESENCE_VMS_PUBLISHER_SECRET`, and the body's
`teamId` is trusted only behind that check.

The control plane (`/v1/control/socket`) is the successor channel: instead of
a bare revision nudge, one `AccountControlPlane` Durable Object per verified
Stack user streams the facts themselves. On `hello` the DO replies `hello_ack`
and streams each fact as it becomes ready: `directory` (proxied server-side
from `GET api/devices/iroh` with the connection's own bearer token, one
immediate retry on connection-level failure), `relay_passes` when the hello
asked for them (proxied from `POST api/relay/token`, body `{"endpointId"}`),
then `snapshot_complete` carrying the account route revision. A `hello` whose
`haveRev` equals the current revision skips the directory body
(`resumedFromRev`). While sockets are connected a 60s alarm re-fetches
discovery and broadcasts `hint_update`/`directory` deltas; `publish_hint` is
an instant-propagation announcement fanned out to the account's other sockets
and confirmed against broker truth a few seconds later (phase A never writes
hints upstream — hint registration stays the Mac's own signed HTTPS flow).
Upstream failures produce `error` frames with `retryable`, never a dropped
socket; cached facts keep serving. The DO holds no credentials of its own:
every upstream call uses the connecting socket's bearer, stored per-socket and
deleted at close/expiry. Each control socket closes at the verified Stack
token's expiry or after 15 minutes, whichever comes first; the client
reconnects with a fresh token. A session revoked after upgrade may retain the
socket until that deadline. Wire contract: `schemas/control-plane/*.schema.json`
with generated types in `src/generated/controlPlane.ts` (regenerated by
`scripts/gen-control-plane-types.sh`, drift-guarded in CI). The Vercel origin
is the optional var `CMUX_WEB_BASE_URL` (default `https://cmux.com`).

## Develop

```bash
bun install
bun run typecheck
bun test
bun run dev    # wrangler dev; provide Stack config via .dev.vars or --var
```

`.dev.vars` (gitignored) or `--var` flags supply `STACK_PROJECT_ID` and
`STACK_PUBLISHABLE_CLIENT_KEY` (dev Stack project values). The full local
lifecycle proof, including real Stack sign-in and the alarm-driven timeout, is
`scripts/local-proof.sh` (see header for required env).

## Deploy

Deploys run from `.github/workflows/presence.yml` via manual dispatch on
main: `gh workflow run presence.yml` deploys production, and
`gh workflow run presence.yml -f target=dev` deploys the shared
`cmux-presence-dev` baseline, both with the repository's Cloudflare secrets
(no personal Cloudflare account membership needed). `wrangler deploy` applies
the `[[migrations]]` block atomically with the upload, so Durable Object
storage classes can never lag the deployed code.

Required GitHub repository secrets:

- `CLOUDFLARE_API_TOKEN`: API token with Workers Scripts:Edit on the account.
- `CLOUDFLARE_ACCOUNT_ID`: the Cloudflare account id.

The Worker secret `CONNECTIVITY_INVALIDATION_SECRET` and web server secret
`CMUX_CONNECTIVITY_INVALIDATION_SECRET` must contain the same random value of
at least 32 characters. Likewise the Worker secret `VMS_PUBLISHER_SECRET` and
the web server secret `CMUX_PRESENCE_VMS_PUBLISHER_SECRET` (an independent
value; `openssl rand -hex 32`). Without it `POST /v1/sync/vms` fails closed
and the web backend skips publication.

One-time Worker secrets (survive deploys; production Stack project values).
Run each once on production (`wrangler.toml`) and once on the dev instance
(`--config wrangler.dev.toml`):

```bash
bunx wrangler secret put STACK_PROJECT_ID
bunx wrangler secret put STACK_PUBLISHABLE_CLIENT_KEY
bunx wrangler secret put CONNECTIVITY_INVALIDATION_SECRET
bunx wrangler secret put VMS_PUBLISHER_SECRET
```

Set `SENTRY_DSN` once for production and for each isolated dev Worker. The
Worker sends application exceptions to this DSN using Sentry's envelope API;
missing or unavailable telemetry never changes request behavior.

```bash
bunx wrangler secret put SENTRY_DSN
```

Optional plain var `STACK_API_URL` defaults to `https://api.stack-auth.com`.

### Dev/staging instance

A dev instance runs as `cmux-presence-dev` on the team Cloudflare account
(the same one the regatta subrouter deploys to), configured with the dev
Stack project's Worker secrets:

```
https://cmux-presence-dev.debussy.workers.dev
```

Redeploy it with `gh workflow run presence.yml -f target=dev` (or locally with
`bunx wrangler deploy --config wrangler.dev.toml` if your Cloudflare login has
the account); its `STACK_*` Worker secrets are already provisioned and survive
deploys.

> [!IMPORTANT]
> Use `--config wrangler.dev.toml`, NOT `--name cmux-presence-dev`. The default
> `wrangler.toml` carries the **production** `presence.cmux.dev` custom domain;
> `--name` only overrides the worker name, so it inherits that route and STEALS
> the production domain (detaching it from `cmux-presence`, which breaks prod
> auth since the dev worker uses the dev Stack project). `wrangler.dev.toml` has
> `workers_dev = true` and no custom domain, so the dev instance stays on its
> own `*.workers.dev` URL.
Point a dev Mac build at it with the `CMUX_PRESENCE_BASE_URL` env override or
the `presenceServiceURL` defaults key, plus `presenceHeartbeatEnabled` (see
`Sources/Cloud/PresenceSettings.swift`).

### Working on the worker with several people at once

`cmux-presence-dev` is a **single shared instance** — last deploy wins, and an
unmerged feature (e.g. the paired-Mac backup, which only exists on its branch)
lives ONLY on whoever deployed last. So don't push your branch onto the shared
worker: get your own **isolated** one instead.

```
./scripts/deploy-dev.sh           # deploys cmux-presence-dev-<your-id>
```

Each `cmux-presence-dev-<slug>` is a separate worker with its **own Durable
Object namespace**, so presence + paired-Mac-backup state is fully isolated per
developer — multiple people dogfood worker changes simultaneously without
clobbering each other or the shared baseline. Because Cloudflare secrets are
scoped to each Worker, the script also provisions the new Worker with the dev
Stack Auth values from your shell environment or `.dev.vars`
(`STACK_PROJECT_ID`, `STACK_PUBLISHABLE_CLIENT_KEY`,
`CONNECTIVITY_INVALIDATION_SECRET` and `VMS_PUBLISHER_SECRET`, plus optional
`STACK_API_URL`); it refuses to deploy if those values are missing. Configure
the web backend's `CMUX_CONNECTIVITY_INVALIDATION_SECRET` and
`CMUX_PRESENCE_VMS_PUBLISHER_SECRET` to the same values. The script prints the
worker URL and the env var to export:

```
export CMUX_PRESENCE_BASE_URL=https://cmux-presence-dev-<slug>.<subdomain>.workers.dev
```

Point **every** build in your dogfood loop at it (the Mac that heartbeats AND the
iPhone that subscribes/backs up must share one worker):

- **Mac:** `CMUX_PRESENCE_BASE_URL` env, or `defaults write <tagged-bundle>
  presenceServiceURL <url>`. Resolved by `PresenceSettings`.
- **iOS:** a tapped device app sees no shell env, so the override is read from the
  app's **Info.plist key `CMUXPresenceBaseURL`** (and from `presenceServiceURL`
  UserDefaults / the `CMUX_PRESENCE_BASE_URL` launch env). Resolution precedence:
  env → UserDefaults → Info.plist → Debug default. `ios/scripts/reload.sh` bakes
  `$CMUX_PRESENCE_BASE_URL` into that Info.plist key (next to `CMUXDevTag`, via the
  `CMUX_PRESENCE_BASE_URL` build setting in `ios/Config/Shared.xcconfig` +
  `Info.plist`), so once it is exported a normally-tapped dev device build talks to
  your worker. Empty by default, so release/TestFlight builds are unaffected.

Leave `CMUX_PRESENCE_BASE_URL` unset to use the shared `cmux-presence-dev`
baseline. The durable fix for any feature is to **merge it** — then it ships on
prod via CI and anyone deploying dev from `main` carries it, no coordination
needed.
