import type { LinkRelay } from "./link-relay.ts"
import type { HubRelay } from "./hub-relay.ts"
import type { TeamHub } from "./team-hub.ts"
import type { ChunkCache } from "./chunk-cache.ts"

export interface Env {
  readonly ENVIRONMENT: string
  readonly API_VERSION: string
  /**
   * JSON array of the Stack projects whose users this Worker accepts (see `StackProject` in auth.ts).
   * The first entry is the primary project: rows written before multi-project support belong to it, and
   * STACK_SECRET_SERVER_KEY (when set) is its server key.
   */
  readonly STACK_PROJECTS: string
  readonly TEAM_HUB: DurableObjectNamespace<TeamHub>
  /**
   * How long past the 60 s a "member" answer is trusted anyway it may stand in for one Stack cannot give, ms
   * (src/membership.ts has the rule). Unset or 0: never, as before. At most 30 min.
   */
  readonly MEMBERSHIP_STALE_OK_MS?: string
  /**
   * How long a Mac whose signaling socket closed without a word is still listed online, ms (src/team-hub.ts
   * `OFFLINE_GRACE_MS`, default 8000; 0 announces at once, as before 2026-12-10).
   */
  readonly OFFLINE_GRACE_MS?: string
  /** The link's WebSocket relay (src/link-relay.ts): one object per link session. */
  readonly LINK_RELAY: DurableObjectNamespace<LinkRelay>
  /** Per-pair sealed chunk cache (PROTOCOL.md "Sealed chunk cache"). */
  readonly CHUNK_CACHE: DurableObjectNamespace<ChunkCache>
  /** `off` refuses every relay join with 503 `relay_off` (the kill switch; PROTOCOL.md "WebSocket relay"). */
  readonly LINK_RELAY_MODE?: string
  /** `off` keeps no tail and replays nothing on a rejoin (RFD 0142 R3, src/link-relay.ts `RELAY_TAIL_MS`). */
  readonly LINK_RELAY_TAIL?: string
  /** What one user may relay per minute across all sessions, MiB (default 480: src/relay-access.ts). */
  readonly LINK_RELAY_USER_MIB_PER_MIN?: string
  /** Test only (ENVIRONMENT=test): `1` makes the hub's relay budget call throw (an overloaded hub). */
  readonly LINK_RELAY_TEST_BUDGET_ERROR?: string
  /**
   * `on` turns on the relay-held send queue (RFD 0142 R8, src/relay-hold.ts): a sealed send to a peer that is not
   * joined is acked in one relay RTT and held until it joins. Absent or anything else: off (the default).
   */
  readonly LINK_RELAY_HOLD?: string
  /**
   * `on` turns on the relay's sealed snapshot cache and delta catch-up (RFD 0142 R2 and R9, src/relay-cache.ts,
   * `/v1/relay-cache/...`). Absent or anything else: off (the default); every cache route answers 503
   * `relay_cache_off` and a client keeps today's path (the live link).
   */
  readonly LINK_RELAY_CACHE?: string
  /**
   * `on` turns on the hub's central relay region pick (RFD 0142 O2, src/region-pick.ts): each user's TeamHub learns
   * the relayed link's round trip per network pair and region from the phone's `link_stat` and places the next
   * relay where it ran fastest. Absent or anything else: off (the default); relays are placed by
   * `relayPlacement` alone, as before.
   */
  readonly LINK_RELAY_CENTRAL_PICK?: string
  /** The three-way hub (RFD 0142 R6): "off" refuses every hub join with 503 hub_off; clients keep their per-source path. */
  readonly HUB_RELAY: DurableObjectNamespace<HubRelay>
  readonly HUB_RELAY_MODE?: string
  /** Absent in tests: the memory store is used instead. */
  /** PlanetScale MySQL cmux-next-vitess (readwriter) through Hyperdrive; absent in tests (memory store). */
  readonly PS_MYSQL?: Hyperdrive
  /** Optional: the primary project's server key. Membership and invites then use the Stack server API for that project's users. */
  readonly STACK_SECRET_SERVER_KEY?: string
  readonly TURN_KEY_ID?: string
  readonly TURN_KEY_API_TOKEN?: string
  /** Our own TURN relay (deploy/turn): comma list of turn:/turns: URLs and its shared secret. When both are set, Cloudflare TURN is not used. */
  readonly TURN_SELF_URLS?: string
  readonly TURN_SELF_SECRET?: string
  readonly ICE_TTL_SECONDS?: string
  /**
   * `on` keeps the cached Cloudflare TURN answer in the Cache API of the colo that took the request too (RFD 0142
   * C3, src/ice.ts): a new isolate reads it there before the one shared Durable Object. Absent or anything else:
   * off (the default); every isolate miss reads the Durable Object, as before.
   */
  readonly ICE_COLO_CACHE?: string
  /** Optional owned hop/1 PoP. Both values are required to mint scoped tickets. */
  readonly HOP_RELAY_URL?: string
  readonly HOP_RELAY_TICKET_SECRET?: string
  /** APNs (src/push.ts): all three or none. */
  readonly APNS_KEY_P8?: string
  readonly APNS_KEY_ID?: string
  readonly APNS_TEAM_ID?: string
  /** A second key of the same team for sandbox sends only (push.ts `signingConfig`): both or neither. */
  readonly APNS_SANDBOX_KEY_P8?: string
  readonly APNS_SANDBOX_KEY_ID?: string
  /** Comma-separated bundle ids a phone may register a push token for. */
  readonly APNS_TOPICS?: string
  /** Workers rate limiting bindings (absent in tests that do not configure them). */
  readonly USER_LIMIT?: RateLimit
  readonly ICE_LIMIT?: RateLimit
  readonly INVITE_LIMIT?: RateLimit
  readonly NOTIFY_LIMIT?: RateLimit
  /** Mailbox replies per user (PROTOCOL.md "Reply mailbox"). */
  readonly MAILBOX_LIMIT?: RateLimit
  /**
   * Store-and-forward limits per plan (src/mailbox-limits.ts, PROTOCOL.md "Limits per plan"): JSON keyed by plan.
   * Absent or unreadable: every account gets the free limits.
   */
  readonly MAILBOX_PLAN_LIMITS?: string
  /** Team creations per user (they make Stack teams with the server key). */
  readonly TEAM_LIMIT?: RateLimit
  /** Milliseconds before an isolate retries a failed team hub retire (default 10 s; tests set 0). */
  readonly TEAM_HUB_RETIRE_RETRY_MS?: string
  /** How long a wake waits for the Mac helper's answer, ms (PROTOCOL.md "Starting cmux from a phone"; default 8000). */
  readonly STANDBY_WAKE_WAIT_MS?: string
  /** Connectivity alerts (src/connectivity-alerts.ts): the one desk that posts them. */
  readonly CONNECTIVITY_ALERT_DESK: DurableObjectNamespace<import("./connectivity-alerts.ts").ConnectivityAlertDesk>
  /** Slack bot token (chat:write) of the app that posts connectivity alerts; unset: alerts are kept, not sent. */
  readonly SLACK_BOT_TOKEN?: string
  /** Slack channel id for the cmux team's real phones. */
  readonly CONNECTIVITY_ALERT_CHANNEL?: string
  /** Slack channel id for simulators and agent accounts; unset: their reports are dropped. */
  readonly CONNECTIVITY_ALERT_TEST_CHANNEL?: string
  /** Extra team-domain emails that are agents or services (comma-separated): their reports go to the test route. */
  readonly CONNECTIVITY_ALERT_EXCLUDED_EMAILS?: string
  /** Connectivity reports per user per minute. */
  readonly INCIDENT_LIMIT?: RateLimit
  /** Telemetry (src/telemetry.ts, PROTOCOL.md "Telemetry"): remembers each install's record ids so a retried batch is never exported twice. */
  readonly TELEMETRY_DEDUPE: DurableObjectNamespace<import("./telemetry-dedupe.ts").TelemetryDedupe>
  /** Axiom ingest-only token (`wrangler secret put AXIOM_TOKEN`); unset: telemetry is validated and answered with `note: "export_disabled"`. */
  readonly AXIOM_TOKEN?: string
  /** Axiom dataset; unset: `cmux-ios-telemetry-prod` for ENVIRONMENT=prod, else `cmux-ios-telemetry-preview`. */
  readonly AXIOM_DATASET?: string
  /** `false` (or 0, off, no) is the remote kill switch: the route drops every batch and `/v1/health` says so. Default true. */
  readonly TELEMETRY_ENABLED?: string
  /** The verbose session timeline's own switch (telemetry.ts `timelineEnabled`): unset is on everywhere but production, where only `true` turns it on. */
  readonly TIMELINE_ENABLED?: string
  /** The sample dial `/v1/health` advertises for the phone's own sampling of successes (default 1: every one). */
  readonly TELEMETRY_SAMPLE_EVERY?: string
  /** Telemetry batches per install id (and per signed-in user) per minute. */
  readonly TELEMETRY_LIMIT?: RateLimit
  /** Anonymous telemetry batches per IP per minute. */
  readonly TELEMETRY_IP_LIMIT?: RateLimit
  /** Support chat (src/support.ts, PROTOCOL.md "Support chat"): `true` turns it on; absent or anything else is off (404 support_disabled). */
  readonly SUPPORT_CHAT_ENABLED?: string
  /** Resend API key (the web app's RESEND_API_KEY) that emails the agent a new user message; absent: nothing is sent (logged). */
  readonly RESEND_API_KEY?: string
  /** The notification's From address, a Resend-verified sender (the web app's CMUX_FEEDBACK_FROM_EMAIL). */
  readonly SUPPORT_FROM_ADDRESS?: string
  /** Overrides where the notification goes; unset: SUPPORT_INBOX, the feedback inbox (src/support.ts). */
  readonly SUPPORT_AGENT_ADDRESS?: string
  /** The domain of the Reply-To address `support+<token>@<domain>`, routed to this Worker's `email` handler. */
  readonly SUPPORT_REPLY_DOMAIN?: string
  /** HMAC key of the reply token (src/support-mail.ts); without it the notification has no reply address and every reply is refused. */
  readonly SUPPORT_REPLY_SECRET?: string
  /** Comma list of envelope senders whose replies are accepted (the agent's own addresses). */
  readonly SUPPORT_AGENT_SENDERS?: string
  /** Bearer secret of `POST /v1/support/agent/replies` (the iMessage bridge); unset: the route refuses every call. */
  readonly SUPPORT_BRIDGE_SECRET?: string
  /** Support messages a user may post per minute. */
  readonly SUPPORT_LIMIT?: RateLimit
  // Test only (ENVIRONMENT=test).
  /** JSON {userId: displayName}: the Stack display name a support notification names (src/stack.ts userDisplayName). */
  readonly STACK_TEST_NAMES?: string
  /** JSON {userId: {email, verified}} (primary project), {"<projectId>:<userId>": ...} for the others. */
  readonly STACK_TEST_EMAILS?: string
  readonly STACK_TEST_JWKS?: string
  /** JSON {userId: [teamId]} for primary-project users, {"<projectId>:<userId>": [teamId]} for the others; replaces Stack membership calls. */
  readonly STACK_TEST_TEAMS?: string
  /** Test only: `userTeams` sends its real request to this base URL instead of the fixture above (scripts/fault-proof). */
  readonly STACK_TEST_API?: string
  /** A fake MySQL connection: the store is the MySQL store on it instead of the memory store (test/schema-probe.test.ts). */
  readonly TEST_MYSQL_CONN?: import("./store-mysql.ts").MysqlConn
  /** test/telemetry.test.ts: the contract/telemetry/*.json files by name, the Swift histogram bounds and the Swift record kinds (vitest.config.ts). */
  readonly TEST_TELEMETRY_CATALOGS?: string
  /** JSON {dev, prod}: each deployed environment's ratelimits, Durable Object binding names, migration tags and vars (vitest.config.ts). */
  readonly TEST_DEPLOYED_BINDINGS?: string
  readonly TEST_SWIFT_HISTOGRAM_BOUNDS?: string
  readonly TEST_SWIFT_TELEMETRY_KINDS?: string
  /** JSON {dev, prod}: each deployed environment's APNS_TOPICS from wrangler.jsonc (vitest.config.ts). */
  readonly TEST_DEPLOYED_APNS_TOPICS?: string
}
