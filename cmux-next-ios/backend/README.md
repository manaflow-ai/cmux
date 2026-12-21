# cmux-mobile-api

Cloudflare Worker for the cmux-next-ios app. It implements the HTTP and signaling
parts of [`../PROTOCOL.md`](../PROTOCOL.md), which is the contract.

- `src/index.ts`: routes, Stack JWT auth, validation.
- `src/team-hub.ts`: `TeamHub` Durable Object, one per **user** and build space (named
  `user:<owner key>` from the verified token, `dev:<slug>|user:<owner key>` for a dev
  build's `X-Cmux-Build-Space`; SQLite-backed, hibernating
  WebSockets): signaling admission, Mac presence of the user's own devices
  (no data relay: WireGuard without UDP uses TURN over TLS), 60 s membership
  cache. A hub binds its owner on first use and refuses calls for another.
  Teammates never share a hub (PROTOCOL.md "Signaling WebSocket"). A hub is
  created with a `locationHint` from the caller's geolocation
  (`locationHintFor` in `src/index.ts`), since a hub never moves and
  free-plan requests are sometimes received in a far colo.
  `GET /v1/teams/:teamId/hub` reports the ingress colo and the hub's colo.
- `src/store.ts`, `src/schema.ts`, `drizzle/`: PlanetScale Postgres through
  Hyperdrive (Drizzle). Tests use an in-memory store.
- `src/stack.ts`: Stack team membership and invitations.
- `src/ice.ts`: Cloudflare Realtime TURN credentials (1 h TTL; `turn:false` in the answer when none could be included).
- `src/telemetry.ts`, `src/telemetry-dedupe.ts`: `POST /v1/diagnostics/telemetry`, validated from `contract/telemetry/*.json`, exported to Axiom (PROTOCOL.md "Telemetry"; secret `AXIOM_TOKEN`).
- `src/push.ts`: APNs sender for `POST /v1/devices/:deviceId/notify` (fixed text per event kind; never agent output).
- `src/support.ts`, `src/support-store.ts`, `src/support-mail.ts`: the support chat (PROTOCOL.md "Support chat", below).
- Rate limits: Workers rate limiting bindings per env (`ratelimits` in `wrangler.jsonc`), keyed by the caller's owner key (the Mac for notify). Tests run without them.

## Environments

| Env | Worker | URL | Database |
| --- | --- | --- | --- |
| `dev` | `cmux-mobile-api-dev` | https://cmux-mobile-api-dev.debussy.workers.dev | PlanetScale Postgres `cmux/cmux-mobile-dev`, branch `main`, role `cmux-mobile-api`, Hyperdrive `cmux-mobile-dev` (`e4fd2e88cfcd4f00841ddc5b49c3ee06`, caching disabled) |
| `prod` | `cmux-mobile-api-prod` | https://mobile-api.cmux.dev (custom domain; also https://cmux-mobile-api-prod.debussy.workers.dev) | PlanetScale Postgres `cmux/cmux-mobile-prod` (its own database, single node, us-east), branch `main`, role `cmux-mobile-api`, Hyperdrive `cmux-mobile-prod` (`11158756425f41469964743aab2f6319`, caching disabled). Accepts only the production Stack project |

### Resource names

Production naming (2026-10-20). "cnx" was a development tag; nothing ships under it.
Durable Object namespaces carry the name the Worker had when the namespace was created
(`<worker>_TeamHub`); Cloudflare keeps that label when a Worker is renamed and it is
never shown to anyone. The class itself is `TeamHub`.

| Resource | Before | Now |
| --- | --- | --- |
| Dev Worker | `cnx-ios-api-dev` | `cmux-mobile-api-dev` (renamed in place: same script id, secrets and hub namespace) |
| Prod Worker | `cnx-ios-api-prod` | `cmux-mobile-api-prod` (renamed in place) |
| Prod host | `cnx-ios-api.cmux.dev` | `mobile-api.cmux.dev` |
| Dev Hyperdrive | `cnx-ios-dev`, then `cmux-next-ios-dev` | `cmux-mobile-dev` (same id) |
| Prod Hyperdrive | `cnx-ios-prod`, then `cmux-next-ios` | `cmux-mobile-prod` (same id) |
| Dev database | `cmux/cnx-ios`, then `cmux/cmux-next-ios-dev` | `cmux/cmux-mobile-dev` |
| Prod database | `cmux/cnx-ios-prod`, then `cmux/cmux-next-ios` | `cmux/cmux-mobile-prod` |
| Database role | `cnx-ios-dev` / `cnx-ios-prod`, then `cmux-next-ios-dev` / `cmux-next-ios` | `cmux-mobile-api` in each database |
| Local wrangler name | `cnx-ios-api-local` | `cmux-mobile-api-local` (never deployed) |
| npm package | `cnx-ios-api` | `cmux-mobile-api` |
| APNs topics | `dev.cmux.cnx`, `dev.cmux.cnx.cnx`, `dev.cmux.cnx.prod` | The App Store app uses `com.cmux.app` and cmux INTERNAL uses `dev.cmux.app.internal`. See `APNS_TOPICS` in `wrangler.jsonc` for each environment's registration list. |
| Rate limit namespaces | 4101-4105 (dev), 4201-4205 (prod) | unchanged (numeric ids, no names) |

Rate limit namespaces are numbers, the TURN key and the APNs key are shared team
credentials (1Password "Cloudflare TURN Server API Key" and "cmux-next iOS APNs Auth
Key (dev.cmux.app.internal)"); none of them carried the dev tag.

`STACK_PROJECTS` in `wrangler.jsonc` lists the Stack projects whose users an
environment accepts, primary first (id, label, publishable key or `""`, invite
callback). The dev Worker accepts the dev project (primary) and the production
project for testing; production app builds use the prod Worker. A user
is (project, sub): see PROTOCOL.md "Identity and auth".

Cloudflare account `0c1675e0def6de1ab3a50a4e17dc5656`. Run wrangler as
`bunx wrangler@4` (OAuth login).

## Secrets

Set per environment with `bunx wrangler@4 secret put <NAME> --env <env>`.
Pipe values from 1Password; never paste or echo them.

| Name | Source | Required |
| --- | --- | --- |
| `TURN_KEY_ID` | 1Password `Cloudflare TURN Server API Key` (vault Shared), the "Turn Token ID" in its notes | for TURN (else `/v1/ice` is STUN only) |
| `TURN_KEY_API_TOKEN` | same item, field `credential` | for TURN |
| `APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID` | The team's APNs signing key (`.p8`, PKCS#8 PEM), its key ID and team `7WLXT3NR37`. The key must allow each intended production topic. A topic-specific key can cover multiple apps. Without these settings, `notify` returns `configured:false`. | for push |
| `APNS_SANDBOX_KEY_P8`, `APNS_SANDBOX_KEY_ID` | a second APNs auth key of team `7WLXT3NR37` that is enabled for Sandbox, and its key id. Use these only when the main key was made for Production alone (APNs then answers every sandbox send `403 BadEnvironmentKeyInToken`, as on dev, cmuxterm-hq goals/ios-push-e2e.md experiment 2). They sign only the sandbox sends (Simulators, Xcode installs), and production sends keep the main key. Set both or neither | for sandbox push when the main key is Production-only |
| `STACK_SECRET_SERVER_KEY` | Stack server key of the env's primary project | optional; without it membership and invites use the caller's own token (always the case for the other projects) |
| `SLACK_BOT_TOKEN` | 1Password `cmux NEXT iOS Alerts Slack bot token` (vault Shared), field `credential`: the Bot User OAuth Token of the Slack app **cmux NEXT iOS Alerts** (app `A0CHSEK85BN`, Manaflow workspace): the app made only for connectivity alerts (`chat:write` only; a member of #cmux-next-ios-alerts). Never another app's token | for connectivity alerts (else they are kept, not sent) |

`CONNECTIVITY_ALERT_CHANNEL` (real team phones) and `CONNECTIVITY_ALERT_TEST_CHANNEL` (simulators, Debug builds,
agent accounts; their posts say "Test route") are plain `vars` in `wrangler.jsonc`, both `C0CHDSZJYU9`
(#cmux-next-ios-alerts) on dev and prod: nothing of this feature posts anywhere else. Do not also set them as
secrets (a var and a secret cannot share a name). `CONNECTIVITY_ALERT_EXCLUDED_EMAILS` (optional) lists extra
team-domain accounts that are agents or services, comma-separated (`cmux-agent-*` is always excluded).

```bash
op read "op://Shared/cmux NEXT iOS Alerts Slack bot token/credential" | tr -d '\n' \
  | bunx wrangler@4 secret put SLACK_BOT_TOKEN --env prod
op item get lqvg75d4awzbveq7ny5gyfeyd4 --fields notesPlain | grep -oE '[0-9a-f]{32}' | head -1 | tr -d '\n' \
  | bunx wrangler@4 secret put TURN_KEY_ID --env dev
op read "op://Shared/lqvg75d4awzbveq7ny5gyfeyd4/credential" | tr -d '\n' \
  | bunx wrangler@4 secret put TURN_KEY_API_TOKEN --env dev
```

`--env prod` takes the same two TURN secrets (set 2026-10-13). Check `op whoami` first: a failed `op` call pipes an empty value and wrangler
stores it.

### When APNs returns `TopicDisallowed`

`APNS_TOPICS` controls which bundle IDs the Worker accepts at registration. Apple checks
the signing key separately on each send. A healthy Worker can deliver to INTERNAL while
Apple rejects the App Store app.

1. Check the failed send's environment in `notify.failures`. For the App Store app and
   INTERNAL, match the production key ID under [Apple Developer → Keys](https://developer.apple.com/account/resources/authkeys/list).
   The key name can still say INTERNAL when it covers both apps.
2. For a topic-specific key, open **Edit → Apple Push Notifications service → Edit → Topics**.
   Use **+** to add the missing bundle ID. Keep existing topics selected, save the configuration
   and the key, then reopen it and verify both `com.cmux.app` and `dev.cmux.app.internal`.
   Editing the topic list keeps the existing signing key and Worker secrets in place.
3. Send a test to an account with real registrations for both apps. Check `sent`, `failed`,
   `skipped` and `dropped` in the Mac host's `push reported` log, then confirm receipt on
   the phone. APNs can return `BadDeviceToken` for a fake token before checking the topic.

### Database

The database URL is only in the Hyperdrive config. To create one:

```bash
pscale role create cmux-mobile-<env> main cmux-mobile-api --org cmux --inherited-roles postgres --format json > /private/path/role.json
bunx wrangler@4 hyperdrive create cmux-mobile-<env> --connection-string="$(jq -r '.database_url | split("?")[0]' /private/path/role.json)"
```

## Migrations

```bash
bun install
bunx drizzle-kit generate --name <change>       # after editing src/schema.ts
DATABASE_URL="$(jq -r .database_url /private/path/role.json)" bunx drizzle-kit migrate
```

Run migrations as the Worker's own role (`cmux-mobile-api`): it owns the tables and the
`drizzle` schema, and a role with only `--inherited-roles postgres` is refused. drizzle
applies only migrations whose journal `when` is later than the last one applied, so two
branches that each add a migration must not both land with the same index: the second to
land renumbers its migration (file, journal `idx`, snapshot `prevId`) and takes a later `when`.

Apply a migration to a database before deploying the Worker that reads it.
API 0.16.0 (build spaces, PROTOCOL.md "Build spaces") needs the `space` columns
of `mobile_devices`, `mobile_push_tokens` and `mobile_team_prefs` in
cmux-next-vitess: `backend/db/drizzle-mysql/0004_mobile_build_space.sql`
(expand only, applied with `backend/db/migrate-mysql.ts`, a deploy request on
`main`). The Worker names `space` in every statement, so on a database
without them it answers every store request with
`503 store.schema_outdated` naming the migration (a per-isolate probe, logged
once, rechecked until it passes); the 0.15.0 Worker keeps working on a
migrated one (existing rows read as stable). `drizzle/0005_build_space.sql` is the same change for the old
Postgres databases, which the Worker no longer binds.

API 0.13.0 needs `drizzle/0004_push_settings.sql` (the `muted_macs` and
`previews` columns of `push_tokens`): a 0.13.0 Worker on a database without
them fails every `PUT /v1/devices/:id/push` and every notify. The migration
only adds columns, so the 0.12.0 Worker keeps working on a migrated database.

## Test and deploy

```bash
bun install
bunx tsc -p .
bunx vitest run                 # workerd via @cloudflare/vitest-pool-workers
bunx wrangler@4 deploy --env dev
```

## Live smoke test

`scripts/smoke.ts` exercises health, auth rejection, ICE, device upsert, team
Macs, prefs, and a two-client WebSocket exchange (hello, offer/answer, a retired
relay frame refused, refusal, offline presence) against the deployed Worker. It prints
PASS/FAIL lines only, never tokens.

```bash
# The dev test account is 1Password item sirnczouv25kkvpzlbhnpxpqo4.
STACK_EMAIL="$(op item get sirnczouv25kkvpzlbhnpxpqo4 --fields username)" \
STACK_PASSWORD="$(op read 'op://Development/sirnczouv25kkvpzlbhnpxpqo4/password')" \
  bun scripts/smoke.ts
# or with a token already saved to a 0600 file:
CMUX_MOBILE_TOKEN_FILE=/private/path/token bun scripts/smoke.ts
```

`CMUX_MOBILE_BASE_URL` selects another deployment; `STACK_PROJECT_ID` and
`STACK_PUBLISHABLE_CLIENT_KEY` (empty for production) select the Stack project
of the test account; `CMUX_MOBILE_TEAM=personal` runs against
the caller's personal space (`personal-<userId>`) instead of their first Stack team.

## Support chat

PROTOCOL.md "Support chat" is the contract. A prototype: on in dev (`SUPPORT_CHAT_ENABLED` in `wrangler.jsonc`),
unset (off) in production. A user message is emailed through Resend to `SUPPORT_INBOX` in `src/support.ts`, the
feedback inbox the web feedback form (`web/app/api/feedback/route.ts`) sends to. Keys and the reply domain are
Worker secrets of the environment.

| Name | What | Needed for |
| --- | --- | --- |
| `RESEND_API_KEY` | the web app's Resend key | the agent's email |
| `SUPPORT_FROM_ADDRESS` | the notification's From, a Resend-verified sender (the web app's `CMUX_FEEDBACK_FROM_EMAIL`) | the agent's email |
| `SUPPORT_AGENT_ADDRESS` | optional: another inbox instead of `SUPPORT_INBOX` | |
| `SUPPORT_REPLY_DOMAIN` | the domain of `support+<token>@<domain>` | replies (the email's Reply-To) |
| `SUPPORT_REPLY_SECRET` | HMAC key of the reply token (`openssl rand -hex 32`); rotating it voids every earlier Reply-To | replies (the email's Reply-To) |
| `SUPPORT_AGENT_SENDERS` | comma list of the envelope senders whose replies are accepted | replies |
| `SUPPORT_BRIDGE_SECRET` | bearer of `POST /v1/support/agent/replies` (`openssl rand -hex 32`) | the bridge |

Emailing the inbox needs only `RESEND_API_KEY` and `SUPPORT_FROM_ADDRESS`; without them a user message is stored and
logged `support email not configured`. Replies by email need more: enable Email Routing on the reply domain's zone
with subaddressing (so `support+<token>@` keeps its `+detail`), route `support@<domain>` to this Worker (Email
Workers) and set `SUPPORT_REPLY_DOMAIN`, `SUPPORT_REPLY_SECRET` and `SUPPORT_AGENT_SENDERS`. Until then the email has
no Reply-To and the agent answers through the bridge.

Attachments are stored in the database (`mediumblob` / `bytea`, at most 3 x 1.5 MiB per message): the Worker has no
blob store. Move them to R2 before this leaves the prototype.

### Tables

The deployed Worker reads cmux-next-vitess: the tables are
`backend/db/drizzle-mysql/0007_mobile_support_chat.sql` (expand only; hand-written SQL like the other `mobile_*`
migrations, which are not in `schema-mysql/index.ts` or the drizzle journal). An operator applies it to
`development` with `backend/db/migrate-mysql.ts` (and to production through a deploy request) before the switch is
turned on for that database; until then every support route fails. `drizzle/0007_support_chat.sql` is the Postgres
twin (attachments as `bytea`).

### The iMessage bridge (not built)

A watcher on the agent's Mac can turn iMessage answers into replies: it reads new messages from the agent's own
chat (for example with the `imsg` CLI's watch stream), maps each to a thread id (from the notification's Reply-To:
the 32 hex digits after `support+`, dashes put back 8-4-4-4-12), and posts

```bash
curl -sS https://<worker>/v1/support/agent/replies \
  -H "authorization: Bearer $SUPPORT_BRIDGE_SECRET" -H 'content-type: application/json' \
  -d '{"threadId":"<thread id>","body":"<the answer>","clientId":"imsg-<message guid>"}'
```

The iMessage guid as `clientId` makes a repeated post harmless (`200`, stored once). The reply is pushed to the
user's phones like an emailed one. Keep the secret in the Mac's keychain or 1Password, never in a script.
