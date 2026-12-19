# iPhone observability

Goal: know remotely, from data, how the iPhone app behaves for the people who run it: whether its link to a Mac is
flaky, where the latency is, and what crashes, hangs or exhausts the phone. Decided 2026-12-04 (Aziz).

- Connectivity, latency, usage and resource metrics go to **Axiom** through the mobile API. Crashes and hangs go to
  **Sentry**. MetricKit feeds the metrics Sentry does not see (exit reasons, CPU and disk-write exceptions, the OS's
  own daily aggregates) into Axiom; its crash and hang reports are ignored.
- No analytics SDK. Sentry is linked for crashes, app hangs and out-of-memory terminations only (see "Sentry").
- **Who sends:** In the main app (`com.cmux.app`, including its TestFlight distribution) and cmux β (`com.cmux.app.beta`,
  the public TestFlight beta, config `Beta`), two switches on the Settings root itself (its only switches; every other
  row opens a page) decide what a regular account sends. Send crash reports (Sentry) is on for new installations and
  upgrades without a saved choice (`TelemetryPreference.crashReportsDefaultOn`, `diagnostics.crashReports`; an explicit
  Share diagnostics off from before the split keeps it off). Share diagnostics (the uplink to Axiom) is off for them
  (`TelemetryPreference.appStoreDefaultOn`, `diagnostics.share`). An explicit choice survives an update.
  Sharing is always on for cmux team accounts and the separate cmux INTERNAL build (`dev.cmux.app.internal`).
  Here, `TestFlight` in a build configuration means cmux INTERNAL.
- **Identification and retention:** The mobile service verifies the account and attaches an account ID only for
  team accounts. Each usage or diagnostic record carries a random installation ID, even before sign-in. Axiom
  deletes records after 30 days. The service uses the upload address for rate limiting and excludes it from those
  records. Sentry crash reports carry a separate app-on-device hash. Sentry may retain the connection address and
  derives country, region and city from it. See [the privacy inventory](../../docs/privacy.md#telemetry).

## Principles

1. **Record inputs, derive verdicts.** A window carries the evidence and a `classifier_version`, so a wrong rule is
   fixed by recomputing, not by guessing.
2. **Denominators.** Healthy time is recorded, so "flaky" is a rate.
3. **Histograms, not averages.** `LogHistogram` (Packages/Shared/CmuxTelemetryUplink) merges across windows and devices.
4. **Fixed vocabulary.** Codes (one snake_case word, at most 40 characters), numbers, flags, histograms. No free text.
5. **Quiet.** No timers in the background, no new background modes, nothing sent on Low Data Mode or Low Power Mode
   unless the outbox is large, low priority, a few KB an hour.
6. **App channel is not backend environment.** Datasets follow the backend (`cmux-ios-telemetry-prod`,
   `cmux-ios-telemetry-preview`); `client_channel` and `build` are fields. The dev Worker serves production builds
   too, so those land in `-preview`; read both datasets (see the `cmux-cloud-observability` skill).

## Pieces and owners

| Piece | Where | PR |
|---|---|---|
| Record types, `LogHistogram`, `TelemetryUplink.submit` | `Packages/Shared/CmuxTelemetryUplink` | contract (this) |
| Field catalogs, one per kind | `cmux-next-ios/contract/telemetry/<kind>.json` | contract; each lane edits its own kind only |
| Uplink body: disk outbox, batching, upload, kill switch, Share switch | `CmuxTelemetryUplink` | uplink |
| `POST /v1/diagnostics/telemetry`, validation from the catalogs, Axiom export | `cmux-next-ios/backend/src/telemetry.ts` | backend |
| Connection ledger and cause classifier | `CmuxMobileLive` | ledger |
| Sentry (crashes, hangs, OOM) with scrubbing and breadcrumbs | `CmuxSentryTelemetry`, app | sentry |
| MetricKit subscriber, resource sampler, unclean-exit sentinel | `CmuxMobileModel` / app | resources |
| Latency windows (link, RPC, terminal, streams) and usage counters | per surface | latency |
| Workspaces list fetch (`workspace_list_fetch`, `ttu` `ws_list_*`) | `CmuxMobileModel` (`WorkspaceListLoad`, `WorkspaceListLoadTelemetry`) | list telemetry |
| Settings → Send crash reports and Share diagnostics (the root's switches); Settings → Help → Diagnostics (Copy Logs, diagnostic id) | `CmuxMobileSettings` | settings |
| Verbose session timeline (`timeline_event`), manaflow.ai accounts only | `CmuxTelemetryUplink` `Timeline/`, hooks per surface, `cmux-mobile-host` `timeline.rs` | timeline |

## Wire

`POST {mobile-api}/v1/diagnostics/telemetry`, JSON, at most 64 KB and 100 records.

```json
{"version":1,
 "client":{"install_id":"<uuid>","session_id":"<uuid, per launch>","channel":"dev|nightly|production",
           "app_version":"1.2.0","build":"450","config":"AppStore|TestFlight|Production|Debug",
           "simulator":false,"model":"iPhone17,4","os":"27.2"},
 "records":[{"id":"<uuid>","kind":"connection_window","at":"<iso>","window_ms":900000,
             "fields":{"up_ms":812000,"transport":{"code":"wireguard"},"ttu_ms":{"histogram":{"version":1,"counts":[...],"max":0}}}}]}
```

- `fields` encode exactly as `TelemetryRecord.Field` does: a bare number or flag, `{"code": "..."}`, `{"histogram": {...}}`.
- Authentication: the Stack bearer when signed in (the service derives the audience and attaches the account for the
  team only). A signed-out or pre-sign-in phone (a crash before sign-in) may send a small batch without an account token,
  rate limited per install ID and IP address. The installation ID still links records across launches.
- Response: `202 {accepted, rejected:[{id,reason}]}`. A refused record is not retried; `429`/`5xx` are, with the
  outbox backoff (5 s, 30 s, 2 min, 10 min, then 30 min). `/v1/health` advertises `telemetry-v1` and a
  `telemetry` object `{enabled, sample_every}` that is the remote kill switch and sample-rate dial.
- Server-added fields: `received_at`, `colo`, `audience`, `user_id` (team only), `api_version`, `environment`.
- Time: durations are monotonic on the phone; `at` is the phone clock, `received_at` the timeline to trust.

## Uplink

`TelemetryUplink` (Packages/Shared/CmuxTelemetryUplink) is the one door: `submit(_:)` from any thread returns at once.

- **Outbox:** `telemetry-outbox.json` in Application Support, at most 1 MB (oldest dropped first), nothing older than 7
  days, kept across kills. Written a few seconds after records arrive and when the app leaves the front.
- **Sends:** batches of at most 100 records and 64 KB. When the app comes to the front, 3 s after records arrive while it
  is in front, when it enters the background (one short background task, no new background mode), and at once when the
  outbox passes 32 KB or 100 records. The backoff wait and the 3 s wait are timers only in the foreground. Low Data Mode
  and Low Power Mode defer a send (never collection) until the outbox passes 256 KB.
- **Who:** `TelemetryEnablement`: TestFlight always; App Store and Production builds for the cmux team or when
  `TelemetryPreference.appStoreShares()` (the Share diagnostics choice, else the App Store default); Debug builds only
  with `CMUX_TELEMETRY_UPLINK=1` or Settings → Developer → Switches → Telemetry uplink. Off drops records at once and
  deletes the outbox and its file.
- **Kill switch:** `/v1/health` `telemetry: {enabled, sample_every}`, read once per foreground and at most every 15
  minutes. `enabled: false` stops collection and clears the outbox (the dial is still read, so it can come back on);
  `sample_every: N` keeps one in N non-failure `link_event` records and multiplies their `sample_rate` by N.
- **Link events:** `ConnectivityTelemetry` kept records become `link_event`s (`LinkEventTelemetry`): fixed-vocabulary keys
  from the catalog only, never a text field or `detail`.
- **Auth:** the Stack bearer when signed in (refreshed once on a 401), no `Authorization` header otherwise, through the
  app's own `LiveAPI` base URL, build space and token provider.

## Connection ledger (the flakiness question)

Per Mac link, while the app is in the foreground, every millisecond is exactly one of:

| Bucket | Field | Counts against us |
|---|---|---|
| Connected | `up_ms` | – |
| Service unreachable (internet answers, `/v1/health` does not) | `down_service_ms` | yes |
| Dial failed (a Rust error code, transport, path flags) | `down_dial_failed_ms` | yes |
| Dropped while the phone network and Mac were fine | `down_dropped_ms` | yes (the one to alert on) |
| None of the above | `down_unknown_ms` | yes, and reviewed |
| Phone network down, captive portal, or path unusable | `excused_phone_network_ms` | no |
| Mac asleep (hub ping gap) | `excused_mac_asleep_ms` | no |
| Mac offline (presence) | `excused_mac_offline_ms` | no |
| Within 10 s of foreground, a network change or a roam | `excused_grace_ms` | no, tracked |

`foreground_ms = up_ms + Σdown_* + Σexcused_*`, `expected_up_ms = up_ms + Σdown_*`,
availability = `up_ms / expected_up_ms`. The excused rules are the incident detector's (PROTOCOL.md
"Connectivity incidents"); the ledger reuses its inputs, not a second copy of them.

**Rules, `classifier_version` 1** (`ConnectionLedger`, `CmuxMobileLive`; any change to them bumps the version).
A link's time while the app is in front is `up` when connected. Not connected, the first match wins: no phone
network, or the reachability check finds no internet → `excused_phone_network`; the Mac offline (presence, or the
hub's verdict) → `excused_mac_offline`; the hub's verdict that the Mac was asleep → `excused_mac_asleep`; within
10 s of the app coming to the front or the network changing (the detector's settle period; a roam always follows
a network change) → `excused_grace`; the check finds internet but not the service → `down_service`; a dial error
code in the stretch → `down_dial_failed`; the stretch began with a drop → `down_dropped`; else `down_unknown`.
Background time is never counted: the window closes when the app leaves the front, when the link closes and at
sign-out, and otherwise every 15 minutes of foreground time.

- **Re-judged, not final.** A window keeps its stretches (runs of not-connected time) and the evidence (the check's
  answer, the hub's verdict), and picks buckets only when it closes. An answer covers its stretch back to the
  previous answer, so a late one moves the stretch's time; a window already sent is never changed. A stretch
  that crosses a window keeps its evidence in the next one.
- **The check** (captive.apple.com and `/v1/health`, the incident reporter's) is asked only for a stretch that has
  tried with a network for 10 s, again after 30 s while it stays down (15 s after finding the phone offline), and
  never while the link is healthy.
- `reconnects`: connects after the first in a link session. `drops`: the detector's drops (app in front, a
  network, outside the settle period). `ttu_ms`: per connect, the time spent trying with a network. A stretch
  restarts when the app comes to the front or the network changes.
- `longest_expected_down_ms` and its cause: the longest stretch's `down_*` time in the window and the bucket that
  held most of it. `dial_error_code` is the last dial's Rust error code if it is one short word, else `other`.
  `link_id` is random per link session; the Mac's id and name are never in a window.
- Time is `ContinuousClock`; the one 5 s foreground tick of the incident reporter drives it (no second timer).
  It runs for everyone the uplink enables, not only the team.
- **The hub's verdict** (`mac_asleep`) comes from the service in presence: `awake` in `hello`, `presence` and the Mac
  lists (API 0.21.0, PROTOCOL.md "Mac liveness"), by the incident desk's own rule (`macVerdict`: a ping within 45 s).
  `MacLivenessTracker` turns it into `ConnectionLedger.macLiveness`: `false` is `asleep` (`excused_mac_asleep_ms`);
  `true`, `null` and a missing field (an older service, a host that never pinged) are no excuse, counted as before.
  A ledger verdict covers a stretch back to the previous one and holds forward only until the next, so a held
  `asleep` is said again at the incident reporter's tick (no timer of its own) until the service says otherwise or it
  goes stale 120 s after the service last said it, when it ends with one `unknown`. An offline Mac stays presence
  (`excused_mac_offline_ms`), and nothing is fed while the link is up. A verdict covers its stretch back to the
  stretch's start, so a drop up to 45 s before the Mac's last ping may be excused with the sleep that followed it.

## Session timeline (verified manaflow.ai accounts only)

Goal: answer "why was this slow for this person at this time" from data alone. The windows above say how often;
the timeline says what happened, step by step, on both ends. Decided 2026-12-10 (Aziz), built off by default in
production.

- **Who.** Only an account whose primary email, as the service reads it from the verified token, is verified and
  at `manaflow.ai` (exactly that domain; not `cmux.com`, not a subdomain, not the agent accounts). The phone and
  the Mac's phone host ask `GET /v1/diagnostics/timeline` and record nothing until it says `granted`; the service
  refuses a `timeline_event` from anyone else (`not_allowed`) whatever the client believes. Production keeps the
  route off unless the Worker var `TIMELINE_ENABLED` is `true`; it is `true` there since 2026-12-11 (Aziz's
  decision; `"false"` in `wrangler.jsonc` and a production deploy turns it off again).
- **Off switch.** Settings → Developer → Session Timeline → Record Session Timeline. A build without a Developer
  section (TestFlight, App Store) draws that section, with this one row, for granted accounts only. Off stops it
  and deletes what the iPhone kept and what waited to be sent.
- **What.** `timeline_event` records (`contract/telemetry/timeline_event.json`): words, numbers and flags only. A
  word is a literal in the source, a protocol identifier (`TimelineWord.id`: one token of letters, digits, `.`,
  `_`, `-`; anything else becomes `other`), a classified reason (`TimelineWord.reason`) or the SHA-256 prefix of an
  id (`TimelineWord.hash`). There is no way to make a word from a plain string, so a workspace name, a path, chat
  or terminal content, a key or a token cannot be recorded by mistake.
- **Both ends.** The phone says `side: phone`, the Mac's phone host `side: mac` (`cmux-mobile-host` `timeline.rs`).
  Both hash the same ids the same way, so `trace` (phone and Mac together), `peer` and `mac` join them.
- **On the device.** The newest 6,000 events stay in a ring (`telemetry-timeline.json`, Application Support, out of
  backups) whether sent or not; Session Timeline → Copy Timeline reads it. The Mac keeps 4,000 in
  `cmux-mobile-host/timeline.jsonl`.
- **Cost.** Recording an event takes one lock and no I/O. Uploads ride the uplink above: HTTPS to the mobile API,
  never the Mac link, on any network (Low Data Mode and Low Power Mode defer them as for every record). At most
  4 MB of events a UTC day per device: past 80 % the high-volume events (fast requests that worked, RTT samples,
  quick service calls) stay in the ring and are not sent; past 100 % nothing more is sent, and one `meta`
  `budget_used` event says so. A burst over 3,000 events in 10 s is counted (`dropped`) and not kept.

### Events

| Area | Names | Says |
|---|---|---|
| `app` | `launch`, `foreground`, `background`, `memory_warning` | The app's life. |
| `net` | `path`, `path_changed` (phone: `network`, `vpn`, `expensive`, `constrained`); `path_changed` (Mac); `roamed` | The network under the link. |
| `signal` | `up`, `down` + `reason`, `ms` up (Mac) | The signaling socket. |
| `dial` | `start`, `ok`, `failed` + `error_code`, `ms`; `dial_start`, `dial_ok`, `dial_failed`; `step` + `route`, `ms` (each timed step of a dial or roam); `answer_failed` (Mac) | Each dial attempt and where its time went. |
| `link` | `connecting`, `up` + `path`, `down` + `reason`, `ms` up, `path` + `from`, `to`, `rtt` + `rtt_ms`, `phase`, `probe_ok`, `probe_failed`, `dropped`, `media`, `incident` | The link's life. |
| `channel` | `open` + `service`, `lane`, `ms`; `open_failed`; `close` + `trigger` (`mac`, `phone`), `reason_code`, `reason` | Each channel. |
| `request` | `done`, `failed` + `op`, `ms`, `queued_ms`, `first_byte_ms`, `bytes`, `bytes_out`, `error_code` | Every daemon request. |
| `list` | `start` + `resumed`, `first_rows`, `page` + `page`, `rows`, `bytes`, `ms`, `restart`, `page_failed`, `done`/`failed` + `pages`, `bytes`, `total_rows`, `rows_per_s`, `ms`; `delta` + `state` (`unchanged`, `merged`, `behind`, `stale`), `rule` (`refresh`, `bind`), `rows`, `bytes`, `ms` | One whole read of a Mac's workspace list (`start` to `done`), or one catch-up instead of it (`delta`: what changed past the place the phone holds; `behind`: the Mac's order names a row not held yet, one more catch-up follows at once; `stale` is followed by a whole read). |
| `hub` | `ready`, `bind_failed`, `channel_closed`, `channel_recover`, `read_recovered`, `list_whole` | Binds and rebinds of the Mac's lists. |
| `hub` | `chat_reattach` + `state` (`resumed`, `tail`, `forward`, `reread`, `failed`), `trigger` (`link`, `lag`, `retry`, `kept`), `rule` (`kept_too_old`, `rewound`: why it was read again), `pages` (requests), `rows` (records read), `count` (records the Mac held past the chat's last), `ms`, `resumed`, `ok`; `chat_gap` + `pages`, `rows`, `ms` | An open chat catching up after its channel came back: whether it resumed after the last record it holds or was read again, and what the gap behind a `tail` cost to fill. Nothing for a chat's first open. |
| `ui` | `banner_shown`/`banner_hidden` + `state`, `phase`, `rule`, `reason`, `ms` shown; `chat_banner_*`; `rows` + `from`, `to`, `rule`; `dim_shown`/`dim_hidden` + `ms` | What the person saw, why, and for how long. |
| `backend` | `call` + `route`, `status`, `error_code`, `request_id`, `ms` | The phone's calls to the cmux service. |
| `traffic` | `window` + `service`, `bytes_in`, `bytes_out`, `ms` | What used the link, per service per 10 s, on each end. |
| `bandwidth` | `link_window` + `verdict`, `waited`, `behind`, `tx_kbps`, `tx_kbps_p50`, `tx_kbps_peak`, `tx_samples`, `tx_busy_ms`, `tx_kbps_seen`, `rx_kbps_p50`, `rx_kbps_peak`, `rtt_ms`, `rtt_var_ms`, `rtt_min_ms`, `rtt_max_ms`, `pings`, `lost`, `peer_wait_ms`, `gaps`, `bytes_in`, `bytes_out`, `ms`, `path`, `route`, `transport`, and on the phone `network`, `radio`, `vpn`, `expensive`, `constrained`; `lane_window` + `lane`, `own_stream`, `bytes_in`, `bytes_out`, `queued_bytes`, `queue_age_ms`, `blocked_ms`, `ms` | What the link could carry and what waited behind what, per window, on each end ("Bandwidth" below). |
| `meta` | `timeline_on`, `budget_used` | The timeline itself. |

Not covered yet: the phone's own signaling socket and the service calls the Rust link core makes (ICE, signal
upgrade) are inside the FFI; their steps arrive as a dial's `step` events, not as their own. The Mac says a
channel's open, not its close. The two ends name a channel's `service` differently (the phone: `daemon`, `acpmux`,
`chief`; the Mac its channel kinds: `terminal`, `chat`, `control`), so traffic per service joins by `trace` and
time, not by name (seen on the first real run, 2026-12-10).

### Fields

| Field | Type | What it is |
|---|---|---|
| `side` | code | Which end said it: `phone` or `mac`. |
| `area` | code | The part of the session (closed list). |
| `name` | code | The step, one of the app's own words (`up`, `page`, `banner_shown`). |
| `seq` | number | Order within one launch. |
| `t_ms` | number | Monotonic milliseconds since the process started its timeline. |
| `launch` | code | Random per process launch (8 characters). |
| `trace` | code | SHA-256 prefix of the phone's and the Mac's device ids together: the join key of the two ends. |
| `peer` | code | SHA-256 prefix of the phone's device id. |
| `mac` | code | SHA-256 prefix of the Mac's device id. |
| `link_id` | code | Random per link session (phone), or the link session id hashed (Mac). |
| `outcome` | code | `info`, `success` or `failure`. |
| `reason` | code | Why something ended, classified into a fixed list (`timeout`, `peer_closed`, `turn_lost`, ...); the text is read and thrown away. No match is `other`. |
| `error_code` | code | The link's, the daemon's or the service's own error code (`reply_timeout`, `membership_unavailable`). |
| `reason_code` | code | A channel's close code (`eof`, `reattach`). |
| `state` | code | What is shown or which mode (`reconnecting`, `updating`, `dimmed`, `snapshot`). |
| `phase` | code | The link machine's phase when a banner was decided. |
| `from` | code | The state before a change. |
| `to` | code | The state after it. |
| `rule` | code | The rule that caused a change (`received`, `disconnected`, `redial_backoff`, `mac_list_reading`). |
| `trigger` | code | What kind of thing caused it (`link_phase`, `list_refresh`, `mac`, `phone`). |
| `path` | code | The link's route: direct, tailnet, TURN, TURN over TLS, cmux's relay, none. |
| `network` | code | The phone's network kind. No SSID, address or carrier. |
| `transport` | code | WireGuard, WebRTC or Tailscale. |
| `route` | code | A service route with ids replaced (`get_v1_teams_id_macs`), a dial step's name, or the Mac's path label. |
| `service` | code | The link service a channel carries (`daemon`, `terminal`, `chat`). |
| `lane` | code | Bulk or input stream. |
| `op` | code | The daemon request's name from the RPC catalog (`workspace_list`). |
| `request_id` | code | The cmux service's own id for a request (`X-Request-Id`, `CF-Ray`): what its logs are searched by. |
| `ms` | number | A duration. |
| `queued_ms` | number | Asked to written on the channel. |
| `first_byte_ms` | number | Written to first reply byte. |
| `ttfb_ms` | number | Dial start to first byte. |
| `rtt_ms` | number | One round-trip sample. |
| `retry_in_ms` | number | The backoff before the next dial. |
| `bytes` | number | Reply or page size. |
| `bytes_in` | number | Received in a traffic window. |
| `bytes_out` | number | Sent (a request, or a traffic window). |
| `wire_bytes` | number | Size on the channel when compressed. |
| `rows` | number | Workspaces in a page or a list. |
| `page` | number | Page number. |
| `pages` | number | Pages read. |
| `total_rows` | number | Workspaces in the whole list. |
| `rows_per_s` | number | Workspaces per second over the whole read. |
| `attempt` | number | Dial attempt. |
| `status` | number | HTTP status. |
| `channel` | number | The channel's number on its link. |
| `count` | number | A count (restarts, steps, interfaces, pages in flight). |
| `dropped` | number | Events the burst limit dropped. |
| `max_ms` | number | The largest of a set of durations. |
| `vpn` | flag | A VPN carries the phone's traffic. |
| `expensive` | flag | The system calls the path expensive (cellular, hotspot). |
| `constrained` | flag | Low Data Mode. |
| `resumed` | flag | A list read went on from where an earlier one stopped. |
| `own_stream` | flag | The channel (or, in a `lane_window`, the lane) has its own stream on the link. |
| `verdict` | code | What limited a bandwidth window: `idle`, `app_limited`, `link_limited`, `queue_limited`, `peer_limited`. |
| `waited`, `behind` | code | `queue_limited` only: the lane that waited and the lane that was sending. |
| `radio` | code | On cellular, the radio generation the system reports: `5g`, `5g_nsa`, `lte`, `3g`, `2g`, `unknown`. |
| `tx_kbps` | number | This end's sending rate in kilobits a second: the bytes of the window's saturated seconds over their wire time. Absent when no second was saturated. |
| `tx_kbps_p50`, `tx_kbps_peak` | number | The median and the best of those seconds. |
| `tx_samples`, `tx_busy_ms` | number | How many seconds were saturated, and the writers' wire time in the window. |
| `tx_kbps_seen` | number | The best second sent, saturated or not: a lower bound. |
| `rx_kbps_p50`, `rx_kbps_peak` | number | What arrived: the median of the seconds that received 8 KB or more, and the best second. A lower bound; the peer's `tx_kbps` is the estimate of this direction. |
| `rtt_var_ms`, `rtt_min_ms`, `rtt_max_ms` | number | With `rtt_ms` (smoothed, RFC 6298): its mean deviation, and the window's own least and greatest round trip. |
| `pings`, `lost` | number | Keepalive pings sent in the window, and those given up (sent, never answered, no longer waiting). |
| `peer_wait_ms` | number | Keystroke-to-echo time beyond the round trip: the peer's own delay. |
| `gaps` | number | Readings that came late (the process slept); their rates are left out. |
| `queued_bytes`, `queue_age_ms` | number | A lane's largest backlog in the window, and the longest its oldest frame had waited for the writer (sampled once a second). |
| `blocked_ms` | number | Time the lane's senders waited for room in the window (the link's flow control). |
| `ok` | flag | It worked. |

### Queries

Dataset by backend (`cmux-ios-telemetry-preview`, `cmux-ios-telemetry-prod`); `kind == "timeline_event"`. Take
`trace` (or `user_id`) and a time range from the report, then:

```kusto
// 1. How long did the list take, and why
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "list"
| project _time, side, name, ['page'], rows, bytes, ms, total_rows, rows_per_s, pages, resumed, error_code | sort by _time asc

// 2. Why did "Reconnecting" show at T: every banner with its cause and how long it stayed
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "ui" and name in ("banner_shown", "banner_hidden", "chat_banner_shown", "chat_banner_hidden")
| project _time, name, state, phase, rule, reason, ms | sort by _time asc

// 3. What was the link doing: both ends, one timeline
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area in ("link", "signal", "dial", "net")
| project _time, side, area, name, ['path'], reason, error_code, rtt_ms, ms | sort by _time asc

// 4. Was the backend failing
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "backend"
| summarize calls = count(), failures = countif(ok == false), p95_ms = percentile(ms, 95), ids = make_set(request_id, 5) by route, status, error_code | sort by failures desc

// 5. Who was hogging the link
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "traffic"
| summarize bytes_in = sum(bytes_in), bytes_out = sum(bytes_out) by bin(_time, 10s), side, service | sort by _time asc

// 6. Which requests were slow, and was it the queue or the Mac
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "request"
| summarize n = count(), failed = countif(ok == false), p50 = percentile(ms, 50), p95 = percentile(ms, 95), queued_p95 = percentile(queued_ms, 95), first_byte_p95 = percentile(first_byte_ms, 95), bytes = sum(bytes) by op | sort by p95 desc

// 7. How long were rows dimmed, and what dimmed and undimmed them
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "ui" and name in ("rows", "dim_shown", "dim_hidden")
| project _time, name, ['from'], ['to'], rule, rows, ms | sort by _time asc

// 8. One moment, everything: the 60 s around T on both ends
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area != "request" and area != "traffic"
| project _time, side, area, name, state, ['path'], reason, rule, error_code, status, ms | sort by _time asc

// 9. Where did a dial's time go (its timed steps)
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "dial" and name == "step"
| summarize n = count(), p50 = percentile(ms, 50), max_ms = max(ms) by route | sort by max_ms desc
```

```kusto
// 10. A person's bandwidth, by network and route (each end estimates its own sending direction)
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "bandwidth" and name == "link_window" and isnotnull(tx_kbps)
| summarize windows = count(), p10 = percentile(tx_kbps, 10), p50 = percentile(tx_kbps, 50), p90 = percentile(tx_kbps, 90), rtt_p50 = percentile(rtt_ms, 50), lost = sum(lost), pings = sum(pings) by user_id, side, network, radio, vpn, ['path']

// 11. What limited the link, and how often (count the verdicts)
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "bandwidth" and name == "link_window" and verdict != "idle"
| summarize windows = count(), seconds = sum(ms) / 1000 by user_id, side, ['path'], verdict, waited, behind | sort by seconds desc

// 12. Sessions where one lane waited behind another (our scheduling, not the link)
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "bandwidth" and name == "link_window" and verdict == "queue_limited"
| summarize windows = count(), first = min(_time), last = max(_time) by trace, launch, side, waited, behind | sort by windows desc

// 13. Queue wait against wire time, per lane: is it the link or our own queue
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "bandwidth" and name == "lane_window"
| summarize windows = count(), bytes_out = sum(bytes_out), queue_age_p95 = percentile(queue_age_ms, 95), queued_max = max(queued_bytes), blocked_s = sum(blocked_ms) / 1000 by trace, side, lane, own_stream

// 14. List load time against the throughput of the link it rode (the Mac sends the list)
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and ((area == "list" and name == "done") or (area == "bandwidth" and name == "link_window" and side == "mac" and isnotnull(tx_kbps)))
| summarize list_ms = maxif(ms, area == "list"), rows = maxif(total_rows, area == "list"), mac_tx_kbps = percentileif(tx_kbps, 50, area == "bandwidth") by trace, bin(_time, 1m)
| where isnotnull(list_ms) | sort by _time asc

// 15. Relay share: how much of the time and of the bytes each path carried
['cmux-ios-telemetry-preview'] | where kind == "timeline_event" and area == "bandwidth" and name == "link_window" and side == "phone"
| summarize seconds = sum(ms) / 1000, bytes = sum(bytes_in) + sum(bytes_out) by user_id, ['path'], network
```

For query 2, add `or (area == "link" and name in ("phase", "down", "probe_failed"))`: a banner is recorded by the
Workspaces screen that draws it, so on another screen the link's phase and the rows' dimming say the same thing.

## Bandwidth (the session timeline's `bandwidth` area)

Goal: say later, from the timeline alone, what a person's bandwidth was and what waited behind what. Same gate
as the rest of the timeline (verified manaflow.ai accounts, fixed fields, the day's 4 MB, off in production).
Built 2026-12-11.

- **Where.** `cmux_mobile_link::bandwidth` (Rust), one implementation for both ends: the phone reads it through
  `LinkHandle.bandwidthTick` (`LinkBandwidthTimeline.swift`), the Mac's phone host in `bandwidth.rs`. Each end
  estimates its own sending direction; put the two ends' `link_window`s of one `trace` beside each other for both.
- **Cost.** The send path adds to two atomics once per flushed batch of frames (6 ns measured) and the lane
  counters keep one timestamp per queued frame. Nothing is recorded per frame or per packet. While the timeline is
  on, each end reads the link's totals once a second (about 0.2 µs of arithmetic and three short locks) and closes
  a window every 10 s with traffic, every 5 minutes without; a path change and the link's end close the window in
  progress. While the timeline is off nothing is read.
- **Throughput.** Bytes over the time the writer spent putting them on the wire (feed to flush), never bytes over
  wall time, so an idle link does not read as slow. Only a second in which the writer was held for 500 ms or more
  counts as a sample of the path (`tx_samples`); `tx_kbps` is those seconds' bytes over their wire time,
  `tx_kbps_p50` and `tx_kbps_peak` their median and best. A window with no such second has no estimate, only
  lower bounds (`tx_kbps_seen`, `rx_kbps_peak`).
- **Queue wait against wire time.** `lane_window`: per lane, `queue_age_ms` is how long the oldest frame had
  waited for the writer (our scheduling and the path together), `blocked_ms` how long senders waited for room
  (the link's flow control), `tx_busy_ms` on the `link_window` the wire time. A lane gets its own record when it
  queued or held something, and every lane does when more than one moved bytes.
- **Verdict**, decided on the device in this order: `idle` (under 2 KB moved, nothing queued); `queue_limited`
  (a lane's oldest frame waited 250 ms or more while another lane sent 64 KB or more and at least twice as much:
  `waited` behind `behind`); `link_limited` (three or more saturated seconds, or senders held 500 ms, or a lane's
  own backlog a second old); `peer_limited` (an echo took 300 ms longer than the round trip on a link that was
  not held); else `app_limited` (the link had room).
- **Lanes.** `bulk` and `input` today. The list rides the input stream (#79012), so it is not counted apart from
  the terminal's input at this layer; the request's own `queued_ms` and `first_byte_ms` (area `request`) and the
  list's pages (area `list`) say its time to first and last byte. `chat`, `body` and `list` are in the catalog for
  the chat lanes' streams (cmux#80088), which fill the same `LaneStats`.
- **Size.** A `link_window` is about 840 bytes sent, a `lane_window` about 630. A link that has room: 360 windows
  an hour, 0.3 MB. A saturated link with two lanes: 0.76 MB an hour per end. Idle: 12 windows an hour, 10 KB. On
  the phone a window that had room is high-volume: it stays in the ring but is no longer sent once 80 % of the
  day's budget is used.
- **How close.** On the link rig (`link_list_bench --bandwidth-s 60`, shaped TURN paths, 2026-12-11): each
  window's `tx_kbps` against what the other end received in the same window, 119 windows in 21 runs: median
  error 4 %, 90th percentile 23 %, 102 within 20 %. TURN over TLS and the 8 Mbit/s path: within 12 % in every
  window. The 1.25 Mbit/s path over UDP (a drop-tail queue, with and without 2 % loss): median 10 to 23 % per
  run. The windows a redial falls in are the outliers (up to 192 %): the estimate covers the seconds that were
  saturated, the received bytes cover the whole window.
- **Not measured.** The tunnel's congestion window and pacing rate (cmux-wg does not export them), retransmits
  (the loss here is lost keepalive pings: one ping per 15 s, so a window sees at most a few), and time to first
  byte per lane. The round trip is the link's own ping on the main stream, so on a saturated link it includes that
  stream's queue (seconds, not the path's 65 ms): read `rtt_min_ms`, or the idle windows, for the path.

## Sentry

Crashes, app hangs, watchdog and out-of-memory terminations, release health. Off: screenshots, view hierarchy, replay,
UI and network auto-tracing, request breadcrumbs, `sendDefaultPii`, user context, free text. The terminal and chat are
end-to-end encrypted, so nothing that can capture the screen or the wire is on. Breadcrumbs are the connectivity records
(`ConnectivityTelemetry` sink, `ConnectivityRecord.breadcrumb`): fixed vocabulary for everyone; the team's carry the detail the
record has. Scrubbing: `CmuxSentryScrubbing` first (the Mac's scrubber), then `MobileSentryEventGate`, which keeps only an
allowlist and drops the rest (message, `extra`, user, request, other contexts and tags, free-text exception values, source
lines and variables, any breadcrumb that is not the app's). Same audience gate and Share switch as the uplink.

What a crash report holds (read from a test crash, `CMUX-NEXT-IOS-1`, 2026-12-08): the exception (`SIGSEGV`), its threads and
debug images; the `app` context (version, build, bundle id, `app_id`, and `device_app_hash`, a hashed identifier for the app on the
device that sentry-cocoa adds); the `device` context (model, architecture, memory sizes, `locale`, low-power mode); the `os`
context (version, build, kernel version); the tags `cmux.config` and `cmux.audience`; `user.id`, `email`, `username` and
`ip_address` all empty, no request, no breadcrumbs on a fresh launch. So a crash report is an install-level record (the hash),
carries neither the diagnostic code nor an account id, and is declared linked on the label. Sentry itself adds `user.geo`
(country, region, city) from the connection address even with `user.ip_address` empty; with "Prevent Storing of IP Addresses" off
it also keeps the address. Not done, for the owner to decide: a Sentry Advanced Data Scrubbing rule on `$user.geo.**` (reports
say "Prevent Storing of IP Addresses" alone leaves the geo) removes the location; dropping `app.device_app_hash` and `app_id` in
`MobileSentryEventGate` removes the install-level hash. Either would let the policy and label shrink.

- **Code:** `MobileSentryOptions` / `MobileSentryEventGate` / `MobileSentryRuntime` (`CmuxSentryReporting`, static
  sentry-cocoa on iOS); the start policy and controller `IOSSentry` (`CmuxMobileSentry`); the app calls
  `IOSSentry.shared.launch` first in `CmuxMobileApp.init`. `release` is `cmux-ios@<version>+<build>`, `dist` the build,
  `environment` `dev` (Debug, Demo, Production), `nightly` (TestFlight, cmux INTERNAL) or `production` (App Store); the
  tags `cmux.config` and `cmux.audience` tell builds and audiences apart.
- **DSN:** Info.plist `CmuxSentryDSN`, from the build setting `CMUX_SENTRY_DSN` (project.yml; empty by default). No DSN,
  no Sentry: the SDK is linked and never started. The DSN is never in the repository; the INTERNAL and App Store signer
  jobs read it from the secret `CMUX_IOS_SENTRY_DSN`, a local build from `CMUX_SENTRY_DSN=... xcodebuild ...`.
- **Who runs it** (`IOSSentryPolicy`, with a DSN): Debug and Demo builds always; Production and Release the team's accounts
  only; TestFlight always; App Store the team's accounts, or everyone else when they send crash reports
  (`TelemetryPreference.appStoreSendsCrashReports()`: their choice, else an explicit Share diagnostics choice from before
  the split, else `crashReportsDefaultOn`, which is `true`). The account
  (`RootView`) and the Send crash reports switch (`UserDefaults.didChangeNotification`) re-evaluate it: a change starts or stops the SDK
  (`SentrySDK.close()`) at once, with no relaunch. A report an earlier launch left on disk is sent when Sentry next starts.
  Leaving the team forgets the team's breadcrumbs.
- **dSYMs:** `testflight-build.sh` uploads the archive's dSYMs with `sentry-cli debug-files upload` (in CI on the signer,
  `ios-internal-nightly.yml` and `ios-cmux-testflight.yml`'s upload job: the archive job builds a dispatched sha on a
  shared Mac and holds no secret, so the signer also stamps the DSN into the unsigned bundle before it signs), when `SENTRY_AUTH_TOKEN`, `SENTRY_ORG` and
  `SENTRY_PROJECT` are set and `sentry-cli` is on the PATH; otherwise it logs "skipped". A failed upload warns and does not
  fail the build. By hand: `sentry-cli debug-files upload --org ORG --project PROJECT <archive>/dSYMs`. The token lives in
  1Password and the workflow secret, never in the repository.
- **Privacy:** Match the App Store Connect label to [the app manifest](../App/PrivacyInfo.xcprivacy). The
  diagnostics and usage disclosures below are all linked to the user. None are used for tracking.
  The SDK also supplies its own manifest.

| Data type | App Functionality | Analytics |
|---|---|---|
| Crash Data, Performance Data, Other Diagnostic Data | Yes | No |
| Product Interaction | No | Yes |
| User ID, Device ID, Coarse Location | Yes | Yes |

## Resources

`CmuxMobileResources` (`CmuxMobileKit`) emits three kinds, started once from `CmuxMobileApp.init`. Nothing runs in the
background: no timer, no background mode, no signal handler.

- **`resource_window`**: a sampler that exists only while the app is in the foreground (`didBecomeActive` to
  `didEnterBackground`; a `Task` loop cancelled on leaving). Every 30 s it reads `phys_footprint` (`TASK_VM_INFO`),
  `os_proc_available_memory()`, the thermal state, Low Power Mode, free disk space (at most every 5 min, read away
  from the main thread, so a sample carries the last reading that ended) and `getrusage` CPU time, and folds them
  into one record per 5 minutes of foreground time and one on background entry
  (skipped under 10 s of foreground unless a memory warning arrived; the window then carries into the next foreground).
  `footprint_mb_max/p50` and `avail_mb_min` come from the window's samples (MiB), `thermal_worst` is the worst state seen,
  `low_power` is true if it was on at any sample, `disk_free_mb` is the last reading that had ended (with the app
  in the foreground throughout, the one begun at the window's start: readings and windows are both 5 minutes apart
  and in step; a background entry that itself begins the next reading sends one 300 to 330 s old), `mem_warnings` is the
  `MemoryPressure.warnings` delta since the last record (warnings that arrive in the background land in the next one),
  `cpu_pct_avg` is CPU time over foreground time (cores add up, so 100 is one busy core), `foreground_ms` is the
  foreground time the window holds. **`hangs` and `hang_ms_max` are not sent**: a main-queue ping on a 30 s tick sees a hang
  only if it straddles the tick, so it measures nothing; hangs are Sentry's, and MetricKit's hang histogram arrives in `hang_ms`.
  Free disk space is skipped in App Store builds: the manifest's `DiskSpace` reason E174.1 covers a check before a
  write, not telemetry.
- **`app_exit`, `source: sentinel`**: a file written at launch and refreshed on each foreground tick and each
  transition (`launch-sentinel.json`, Application Support, not backed up). The next launch reads it and reports
  `reason`, `was_foreground`, `runtime_s` (launch to the last beat) and `prev_build`/`prev_version`.
  `clean` is only `applicationWillTerminate`; `app_update` and `os_update` when the build, version or OS build changed;
  everything else is `unknown_unclean`. **iOS rarely says it is ending**: it kills a suspended app for memory, and the
  person's swipe-up, with no callback. `unknown_unclean` with `was_foreground: false` is therefore the common, expected
  case and not a crash; read crashes and out-of-memory kills from `was_foreground: true` and from Sentry.
  Residual false positives: a foreground kill the system makes for a reason the app cannot see (a watchdog, a
  thermal shutdown) is also `unknown_unclean`/`was_foreground: true`, and a force-quit from the app switcher while the app
  is on screen looks the same. MetricKit's own record, below, names the reason a day later.
- **`metrickit_daily` and `app_exit`, `source: metrickit`**: an `MXMetricManagerSubscriber` added at launch. A metric
  payload becomes one `metrickit_daily` record (CPU time, disk writes, peak and suspended memory in MiB, launch and hang
  histograms, hitch ratio, cellular and Wi-Fi bytes, foreground and background seconds, exit counts by reason as
  `exits_*`) and one `app_exit` per exit reason that happened, with a `count`. A diagnostic payload with CPU or
  disk-write exceptions becomes a `metrickit_daily` record carrying only `cpu_exceptions` and `disk_write_exceptions`
  (sum the field over records; a record without it had none). `MXCrashDiagnostic`, `MXHangDiagnostic`, call stack
  trees and the raw JSON are never read. MetricKit redelivers: payloads are identified by source and time range and the
  last 64 are remembered across launches. Histograms put each MetricKit bucket's count at its upper edge, so a quantile
  is an upper estimate. MetricKit delivers on a real device only, about once a day.

### Reading a memory kill

"iOS killed the app for memory" covers two different things; only one is about our footprint. Tell them apart before
anyone profiles anything (2026-12-10: a kill read as an out-of-memory was the kernel clearing out idle apps).

- **In the phone's system log** the exit is `termination reported by launchd (1, N, 9)` from `runningboardd`, or
  `domain:jetsam(1) code:N` from SpringBoard. `N` is xnu's `JETSAM_REASON_*` (`bsd/sys/kern_memorystatus.h`):

  | N | Name | Meaning |
  |---|---|---|
  | 7 | per-process-limit | **Ours.** The app's footprint passed its limit. Almost always in the foreground |
  | 2 | highwater | A process passed its soft limit while idle (extensions and daemons, not the app) |
  | 4 | vm-pageshortage | The phone ran out of free pages and ended the lowest band first: suspended apps |
  | 9 | idle-exit | A daemon that said it may be ended when idle |
  | 17 | long-idle-exit | The reaper: with free pages low it ends, in one batch, processes idle in band 0 for 300 s or more |

  Read three more things from the same log: the app's band (`Set jetsam priority to P`: 100 on screen, 0 suspended), how
  long it had been there, and what else exited in that second. A batch of other apps and daemons with the same code is
  the phone making room, not a fault of ours. The kernel's own lines (`memorystatus: ...`) say how many pages were
  free; a log pulled with a process filter does not have them, and the per-process footprints are only in the phone's
  `JetsamEvent-*.ips` report (Settings → Privacy & Security → Analytics Data, or `devicectl` with the phone connected).
- **In telemetry** a per-process-limit kill is `exits_memory_limit` in `metrickit_daily` and, the same day,
  `app_exit` `unknown_unclean` with `was_foreground: true`. A suspended app that the phone cleared is `exits_jetsam`
  and `unknown_unclean` with `was_foreground: false`: common and expected. How close we come to the limit is
  `resource_window`: `footprint_mb_max + avail_mb_min` is the limit (about 3,376 MiB on the iPhone 16 Pro and 17 Pro
  Max), `mem_warnings` counts the warnings the app answered (`MemoryPressure`: chats, the Feed, terminals and card
  images each give memory back).
- A suspended app's size does not decide whether the reaper takes it (idle time does), so a smaller background
  footprint does not prevent code 17. What a cleared app costs the person is a cold launch; that is where to spend effort.

The pure parts (`MetricKitMapper`, the sentinel's classification, `ResourceWindowAggregator`) take plain structs and an
injected clock; only `SystemResourceProbe`, `MetricKitSubscriber` and `ResourceObservability` touch the system, behind
`#if os(iOS)`.

## LatencyRecorder

One in-memory recorder turns latency samples into `latency_window` records, so a surface never builds one itself.
It lives in `CmuxTelemetryUplink` (`Packages/Shared/CmuxTelemetryUplink/.../Latency/`), the one module every lane
already imports, so Terminal and Transport can call it without a dependency on the model.

```swift
LatencyRecorder.shared.record(surface: .rpc, op: "list_workspaces", ms: 42, outcome: .ok,
                              context: .init(transport: .wireguard, path: .direct))
LatencyRecorder.shared.record(surface: .rpc, op: "list_workspaces", since: start)   // start = LatencyRecorder.shared.now()
```

- **Key:** surface, `op` (one snake_case word; anything else is sent as `other`), and the context: transport, path,
  network, population (`ttu` only), stream kind. A nil `network` is filled from the phone's current network. One
  `latency_window` per key per window.
- **Outcome:** `ok`, `fail` or `timeout`, counted into `ok_count`, `fail_count`, `timeout_count` (`count` is their sum).
  Only `ok` durations enter the `latency_ms` histogram, so its percentiles say how long it takes when it works, and
  the counts say how often it does not. A failure's duration is not recorded.
- **Hot path:** a lock, one counter bump in an array that already exists for the key. No I/O, no timer, no allocation
  after a key's first sample (a test checks it).
- **Windows:** closed after 15 minutes of foreground time, checked by the next sample (nothing runs on a timer), and
  when the app enters the background. A key with no samples sends nothing.
- **Suspension:** time is measured on a monotonic clock that keeps counting while the app is suspended, so a duration
  that began before the app last came to the front (or ended after it left) is dropped, never recorded. One measured
  wholly in the background is kept under `app_foreground = false`, never mixed into the foreground histogram.
  `ForegroundClock` knows which; `TelemetryLifecycle.start()` feeds it from UIKit.
- **Counters** (`LatencyRecorder.Counters`: `bytes`, `freeze_*`, `dropped_frames`, `decoded_fps_p50`,
  `bitrate_kbps_p50`, `input_count`, `output_count`, `dropped_bytes`, `max_queue_bytes`) ride in the same window as a
  key's samples, through `record(surface:op:context:counters:)`: counts add, the p50s keep the newest, the maximum keeps
  the largest. `timeoutCount` adds operations that timed out with no duration (a key that never got output) to
  `timeout_count`. A key with only counters (`stream_quality`, `link_quality`) sends no `latency_ms` or counts. Counters
  are dropped while the app is in the background. A link's own counts are `Counters.link` (`LatencyRecorder.LinkQuality`:
  `probe_*`, `repair_*`, `held_*`, `peak_*`, `drop_*`): counts add, a peak keeps the largest, a zero is not sent, and each
  is sent at most at its catalog `max`.
- **Wall-clock durations:** `recordAcrossSuspension` keeps a duration that is meaningful over a suspension (a push's
  delivery to its opening: the app is usually suspended when the person taps), tagged with the state the app is in now.

What the link lane feeds it:

| Surface | Op | Source |
|---|---|---|
| `link_rtt` | `connect`, `probe` | the round trip a connect measured, and each heartbeat or foreground probe that answered by pong |
| `dial` | the step's name (`signaling_open`, `answer_received`, ...), `total`, `roam_<step>` | the Rust link's step timings, the whole dial (outcome ok, fail or timeout), a network roam's steps |
| `ttu` | `cached_rows`, `link_connected`, `usable`; `link` for a reconnect | `ConnectTimeline` steps measured from the attempt's start; a link that dropped under the phone and came back |
| `link_rtt` | `path_change` | after the link's path changes to a working one, one ping on the link's main stream to its pong: how long the stream took to answer on the new path, behind whatever the tunnel still resends. Given up at 60 s, which counts in `timeout_count` and adds no duration |
| `link_rtt` | `busy` | a ping on the main stream while it carries a transfer (32 KiB in the last two seconds, or 64 KiB queued behind it), at most one every 2 s: what the transport adds to a keystroke's echo behind heavy output, and to anything beside an upload. Given up at 30 s (`timeout_count`): a stream that stalled |
| `link_quality` | `link` | counts only, no `latency_ms`: `probe_count`, `probe_late_count`, `probe_lane_count`; `repair_on_count`, `repair_rebuilt_count`; `held_ms`, `held_bytes`; `peak_up_bytes`, `peak_down_bytes`; `drop_count`, `drop_busy_count`, `drop_probe_count` (below) |

**What the link measures about itself** (`cmux_mobile_link::link_proof` in Rust, read through `MacLink.takeLinkProof()`).
A ping round trip on an idle link says nothing about the cases that were slow: a route change in the middle of output, an
upload on a relayed route, a liveness check behind a full stream. These are the numbers a transport change should move,
so two builds can be compared (see "Did a transport change help").

| Key | What it counts | Read it as |
|---|---|---|
| `probe_count` | liveness checks the app began (`Link::probe`: the heartbeat, a return to the front) | the denominator of the next two |
| `probe_late_count` | checks whose pong was late enough (500 ms, or a quarter of the timeout) that the link also asked on its input lane | `/ probe_count`: how often the main stream was slow to answer |
| `probe_lane_count` | late checks the input lane answered while nothing had arrived on the main stream | each is a redial the lane avoided |
| `repair_on_count`, `repair_rebuilt_count` | loss repair on the built-in tunnel: times Auto turned it on, datagrams rebuilt from repair data | zero on WebRTC and a Tailscale-only link |
| `held_ms`, `held_bytes` | time the main stream wrote with 64 KiB or more queued behind it, and the bytes it took then | `held_bytes / held_ms`: the rate of a transfer the link, not the sender, was holding back |
| `peak_up_bytes`, `peak_down_bytes` | the best single second each way in the window (the largest, not a sum) | a ceiling; a collapsed upload still has one good second, so compare `held_*` for that |
| `drop_count` | links that closed under the app | the denominator of the next two |
| `drop_busy_count` | of those, a transfer was in flight (64 KiB queued, or 256 KiB moved in the link's last seconds) | the "Reconnecting" a person sees mid-upload |
| `drop_probe_count` | of those, a liveness check had failed in the 5 s before | a drop the app made itself after a check heard nothing |

- **No timer.** `LinkController` takes the numbers on the heartbeat's own wake and when the link drops, and
  `LinkConnectivityEvents.measured` records them. A record is keyed by the transport and path the link has when taken, so a
  number measured just before a path change can land under the new path; the network is the recorder's.
- **The two pings are the only traffic this adds**, and only after a path change or during a transfer: an idle link on a
  steady path sends none. They are not the link's own pings (`Link::proof_ping`): `link_rtt` `probe`, the link's ping
  counts and its `link_stat` frame keep their meaning.
- **Durations are recorded when taken**, up to a heartbeat after they were measured, so the suspension rule can drop one
  that ended just before the app came to the front. Counts taken in the background are dropped, like every counter.
- **Not sent, because a record already carries it:** the keystroke round trips (the lane's reply and the quiet-stream echo
  are in Settings → Connection only; `terminal_echo` `keystroke` is the fleet's number); checks that heard nothing
  (`link_rtt` `probe`, `timeout_count` and `fail_count`); the plain round trip (`link_rtt` `connect` and `probe`); the build
  (`app_version`, `build`, `config` in every record's client block).
- **`drop_count` is not `connection_window.drops`.** The ledger counts the detector's drops (app in front, a network,
  outside the settle period) per link session; `drop_count` is every close the controller saw on a live link, per
  transport and path, so the two shares above have a denominator beside them.
- Settings → Connection → Status shows the same measurements for the live link, since it came up.

`ttu` populations: `cold` (a launch with no saved workspace list), `warm` (a launch with one), `foreground` (a return
to the front of a running app), `reconnect` (a drop, not a launch). Usable is the first live workspace row on screen
at launch; on a foreground it is also the live tree arriving or the link answering. Never merge populations.

`launch` has one record per attempt: when it reaches usable (`reached_usable`, `ttu_ms`), or when it ends without (the
next attempt begins, or the app leaves the front). `paired_macs` is the Macs the account's team lists; `prev_exit` is
omitted: the previous launch's exit is the resources section's `app_exit` record, and the launch record does not copy it yet.

`usage_window` comes from `FeatureUsage`: surfaces call `begin`/`end` (or `.tracksFeatureUsage(.files)` on a view),
calls nest and overlap, seconds accrue on foreground time only, and a session is one appearance. Terminal, chat,
browser and gui follow the workspace screen's tab in front (a terminal tab showing its chat face is chat; Screen
Sharing and a phone tab are gui); the Chief and Mac conversation screens are chat too; files are the artifacts browser and previews; voice is the Chief call, its pill and
the agent voice bar. A window closes after 15 minutes of foreground time (at the next `begin` or `end`) and when the
app enters the background, and one with under a second and no session sends nothing.

## Feature surfaces

`CmuxSurfaceLatency` (`Packages/Shared/CmuxSurfaceLatency`) times what a person waits for in the app and hands every
sample to `LatencyRecorder.shared`; it keeps no window, histogram, clock or suspension rule of its own. What is specific
to a surface lives there: which requests are timed, sampling, correlation and freeze detection.

| Surface | Op | What is measured |
|---|---|---|
| `rpc` | `daemon_*`, `acpmux_*`, `other` | a request to the Mac to its reply, by method from a fixed table (`RPCCatalog`): a method not in it is `other`, `session/prompt` (a whole agent turn) is not timed, and `daemon_send` is timed one call in eight |
| `terminal_echo` | `keystroke` | a key typed to the next output within 1 s (a burst is one sample, the oldest key); counters `input_count`, `output_count`, `dropped_bytes`, `max_queue_bytes`, and a key that got no output counts as a timeout |
| `terminal_visible` | `keystroke` | the same key to the frame presented after the engine parsed a batch that began after the echo arrived |
| `terminal_render` | `keystroke` | one output batch handed to the engine to parsed, one batch in four |
| `stream_start`, `stream_frame_age` | the stream kind | a stream asked for to its first decoded frame; host capture to decoded where the host stamps frames |
| `stream_quality` | the stream kind | counters only: `decoded_fps_p50`, `freeze_count` and `freeze_ms` (a gap over 300 ms between frames, or an answer to input slower than the page's), `dropped_frames`, `bitrate_kbps_p50` |
| `upload`, `download` | `attachment`, `file_preview` | a real transfer's duration and `bytes` |
| `push_open` | `notification` | a push's delivery (`UNNotification.date`) to its opening: wall clock, kept in any app state (`recordAcrossSuspension`), 0 to one hour, and it includes the time the person took to tap |

A request that ends because the person left (a cancellation) records nothing. The link's transport and path tag each
sample (`PhoneSurfaceLatency`, read from the link at most every 5 s); the network is the recorder's. The pure parts
(`RPCLedger`, `TerminalLatencyMeter`, `StreamQualityTracker`) take an injected clock and a reporter over a recorder the
test scripts.

## Workspaces list fetch

How long a Mac's whole Workspaces list takes to reach the phone, where the time went, and what it cost on the wire.
It is measured once, as `WorkspaceListLoad` (`CmuxMobileModel`, recorded by `WorkspaceListLoadRecorder.shared` from
the link, the daemon channel, each list page and the list's "Updating…"), and read three times: the Performance page,
the fetch benches, and telemetry (`WorkspaceListLoadTelemetry`, an observer of the recorder that `ConnectTimeline.
followApplicationState` starts). A load starts when the setup batch goes out on a new daemon channel and ends when the
list is live and the reads after it (`list-personal`, `sidebar_layout.get`, `sidebar.get`) are in. It leaves in two
shapes.

**Team only.** Everything this section adds (the `ws_list_*` samples, the `workspace_list_fetch` record, and the
`wg_handshake`, `daemon_channel_open` and `first_daemon_response` ops below) is sent only while the session timeline
is on for the account (`SessionTimeline.isOn`: a verified manaflow.ai account the service granted, and the person's
switch). Production grants only those accounts (its Worker runs with `TIMELINE_ENABLED` since 2026-12-11), so every
other phone on production sends none of it. Opening it to every telemetry-on build is a separate, explicit decision: drop the `team` gate at the three
call sites.

- **`ttu` latency samples**, sent the moment a load ends, keyed by the row shape (`full`, `omit`, `slim`, with `_z`
  when compressed): `ws_list_first_<shape>` (setup sent to the first rows on screen) and `ws_list_whole_<shape>` (to
  the whole list live, with its wire `bytes` as a counter; a failed, refused or broken-off load counts as `fail`), by
  `population` (`cold`: the Mac's first list this run; `reconnect`: read again after the link or channel came back),
  transport, path and network. A pull to refresh sends no sample. These ride the existing `latency_window`, so p50/p95
  hold even where records were dropped.
- **`workspace_list_fetch`**, one record per load (contract/telemetry/workspace_list_fetch.json): `load` (`cold`,
  `reconnect`, `refresh`), `attempt` (`launch`, `foreground`), `outcome` (`complete`, `partial`, `failed`, `refused`,
  with `reason_code`), `rows`, `pages`, `replies`, `wire_bytes` (as they crossed the channel, compressed with
  `deflate-v1`) and `text_bytes` (after inflating), the capability words (`deflate`, `omit_empty`, `slim`, `paged`),
  `link_up_ms` and `channel_open_ms` (from the launch or the return to the front), `handshake_ms`, and from the load's
  start `first_row_ms`, `whole_ms`, `updating_ms` (to the top "Updating…" going away), `setup_ms`, `page_wait_ms`
  (round trips plus the Mac's serve time), `page_transfer_ms`, `apply_ms`, `reads_ms`, with `biggest_phase` naming the
  slowest; then `transport`, `path`, `network`. A complete load's record waits up to 60 s for "Updating…" to go away
  (`WorkspaceListLoadTelemetry.updatingWait`), so it carries `updating_ms`. At most 60 an hour per phone
  (`recordsPerHour`); the next one sent carries `dropped_before`. No Mac id, name, workspace or tab text. A new kind:
  the Worker must be deployed with its catalog before phones send it (below, "Adding a field"); until then the service
  refuses these records and the `ttu` samples carry the numbers.

"Updating…" shows over saved rows once a refresh has lasted the quiet bound (`QuietStatusGate.threshold`, 10 s), so
`updating_ms` past 10 s is how long the notice stayed up.

Beside it, the connection steps the list waits on, all `latency_window`:

| Surface | Op | What |
|---|---|---|
| `dial` | `wg_handshake` | the WireGuard handshake: the dial's `wg_resp_received` mark less `wg_init_sent` |
| `dial` | `total`, each step | the whole dial and its steps (existing) |
| `ttu` | `link_connected`, `daemon_channel_open`, `first_daemon_response` | launch or foreground to the link up, to the Mac's daemon channel open, and to the setup's answer (`ConnectTimeline`) |
| `ttu` | `link` (`reconnect`) | a drop to the link back (existing); `connection_window` `reconnects` and `link_event` `reason_code` say how often and why |

**p50/p95 of the whole list by network, path and shape** (from the `ttu` windows; the team's phones):

```bash
axiom query "['cmux-ios-telemetry-preview'] | where kind == 'latency_window' and surface == 'ttu' and op startswith 'ws_list_whole_' | extend shape = substring(op, 14) | summarize windows = count(), reads = sum(ok_count), failed = sum(fail_count), p50_ms = percentile(latency_ms_p50, 50), p95_ms = percentile(latency_ms_p95, 95), wire_kb = round(sum(bytes) / 1024.0 / sum(ok_count), 0) by network, path, shape, population | order by network asc, path asc, shape asc" -f table --start-time <UTC_START> --end-time <UTC_END>
```

**The same per read**, exact percentiles, once the Worker takes `workspace_list_fetch`:

```bash
axiom query "['cmux-ios-telemetry-preview'] | where kind == 'workspace_list_fetch' and outcome == 'complete' | extend shape = strcat(iff(slim, 'slim', iff(omit_empty, 'omit', 'full')), iff(deflate, '_z', '')) | summarize reads = count(), installs = dcount(install_id), p50_ms = percentile(whole_ms, 50), p95_ms = percentile(whole_ms, 95), first_p50_ms = percentile(first_row_ms, 50), rows_p50 = percentile(rows, 50), wait_p50_ms = percentile(page_wait_ms, 50), updating_p95_ms = percentile(updating_ms, 95), wire_kb_p50 = percentile(wire_bytes, 50) / 1024, ratio = round(sum(text_bytes) * 1.0 / sum(wire_bytes), 1) by network, path, shape, load, biggest_phase | order by network asc, path asc, shape asc" -f table --start-time <UTC_START> --end-time <UTC_END>
```

Read `-prod` too (principle 6). The p95 of per-window p95s is an upper hint, not an exact percentile: compare
`workspace_list_fetch` where it exists.

## Did a transport change help: before and after by build

Every record names its build (`app_version`, `build`, `config`), so a change to the link is read by comparing the build
that has it with the one before, per `transport` and `path`. Use the Axiom CLI as the `cmux-cloud-observability` skill
says (`axiom auth status` first; a read token, never an ingest token), with an explicit UTC range. Read
`cmux-ios-telemetry-prod` and `-preview` both (principle 6). A dataset in which no record carries a field yet answers
`field '<name>' not found`: that is "no data", not a broken query. A share whose denominator is 0 prints `<nil>`.

`latency_ms` is the histogram's 15 bucket counts, with upper bounds 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000,
10000 and 30000 ms and then the overflow bucket. Sums of buckets merge exactly across windows and phones; a percentile of
the per-window `latency_ms_p50` does not, so compare shares over a bound first and treat `median_of_windows` as a hint.

1. **The two durations, every build** (`path_change`, `busy`; the same query reads `probe` and `connect`):

```bash
axiom query "['cmux-ios-telemetry-prod'] | where kind == 'latency_window' and surface == 'link_rtt' and op in ('path_change', 'busy') | extend over_500 = toint(latency_ms[9]) + toint(latency_ms[10]) + toint(latency_ms[11]) + toint(latency_ms[12]) + toint(latency_ms[13]) + toint(latency_ms[14]), over_2s = toint(latency_ms[11]) + toint(latency_ms[12]) + toint(latency_ms[13]) + toint(latency_ms[14]) | summarize windows = count(), installs = dcount(install_id), answered = sum(ok_count), given_up = sum(timeout_count), over_500ms = sum(over_500), over_2s = sum(over_2s), median_of_windows = percentile(latency_ms_p50, 50), slowest_ms = max(latency_ms_max) by op, app_version, build, transport, path | extend pct_over_500ms = round(100.0 * over_500ms / answered, 1), pct_over_2s = round(100.0 * over_2s / answered, 1), pct_given_up = round(100.0 * given_up / (answered + given_up), 1) | order by op asc, transport asc, path asc, build asc" -f table --start-time <UTC_START> --end-time <UTC_END>
```

2. **The counts, every build** (`link_quality`):

```bash
axiom query "['cmux-ios-telemetry-prod'] | where kind == 'latency_window' and surface == 'link_quality' | summarize windows = count(), installs = dcount(install_id), probes = sum(probe_count), late = sum(probe_late_count), lane = sum(probe_lane_count), repair_on = sum(repair_on_count), rebuilt = sum(repair_rebuilt_count), held_ms = sum(held_ms), held_bytes = sum(held_bytes), peak_up_bytes = max(peak_up_bytes), peak_down_bytes = max(peak_down_bytes), drops = sum(drop_count), drops_busy = sum(drop_busy_count), drops_after_probe = sum(drop_probe_count) by app_version, build, transport, path | extend pct_probes_late = round(100.0 * late / probes, 1), held_kib_per_s = round(held_bytes / 1024.0 / (held_ms / 1000.0), 0), pct_drops_busy = round(100.0 * drops_busy / drops, 1), pct_drops_after_probe = round(100.0 * drops_after_probe / drops, 1) | order by transport asc, path asc, build asc" -f table --start-time <UTC_START> --end-time <UTC_END>
```

3. **Two builds side by side**, one row per op, transport and path (put the two `build` values in; for the counts, swap
   the `where` for `surface == 'link_quality'` and the sums for `sumif(held_bytes, build == '<A>')` and so on):

```bash
axiom query "['cmux-ios-telemetry-prod'] | where kind == 'latency_window' and surface == 'link_rtt' and op in ('path_change', 'busy') and build in ('<BEFORE>', '<AFTER>') | extend over_500 = toint(latency_ms[9]) + toint(latency_ms[10]) + toint(latency_ms[11]) + toint(latency_ms[12]) + toint(latency_ms[13]) + toint(latency_ms[14]) | summarize before_n = sumif(ok_count, build == '<BEFORE>'), after_n = sumif(ok_count, build == '<AFTER>'), before_slow = sumif(over_500, build == '<BEFORE>'), after_slow = sumif(over_500, build == '<AFTER>'), before_given_up = sumif(timeout_count, build == '<BEFORE>'), after_given_up = sumif(timeout_count, build == '<AFTER>'), before_installs = dcountif(install_id, build == '<BEFORE>'), after_installs = dcountif(install_id, build == '<AFTER>') by op, transport, path | extend before_pct_over_500ms = round(100.0 * before_slow / before_n, 1), after_pct_over_500ms = round(100.0 * after_slow / after_n, 1) | project op, transport, path, before_installs, after_installs, before_n, after_n, before_pct_over_500ms, after_pct_over_500ms, before_given_up, after_given_up | order by op asc, transport asc, path asc" -f table --start-time <UTC_START> --end-time <UTC_END>
```

Reading the answer: worked when the share over the bound, the given-up count or the held rate moves the right way on the
paths the change was for (`relay`, `turn`, `turn_tls`), with enough samples on both sides (`*_n`, `windows`) from more
than a couple of installs; regressed when it moves the wrong way there or on `direct`; did nothing when both sides are
within what two windows of the same build differ by. One install on each side is one person's network, not the build.
Two builds are only comparable over the same days if the same people ran both, so prefer TestFlight builds a day apart.

## Adding a field

Edit the kind's catalog (`contract/telemetry/<kind>.json`) and emit it; the backend refuses a key the catalog does not
list. Nothing else in the contract changes.

**Order.** The Worker compiles the catalogs in, so it must be deployed with the new key before a phone that sends it:
a record with a key (or a `values` code) the running Worker does not list is refused whole, and a refused record is not
retried (the rest of its batch still lands). A new `op` needs no deploy (`op` is any code). The dev Worker deploys when
the change merges (`mobile-worker-dev-deploy.yml`); production moves only when asked: a PR that adds one dated line to
`.github/mobile-worker-prod-deploy/request` (`mobile-worker-prod-deploy.yml`; a catalog change has no migration, so its
`PROD_DB_LATEST_MOBILE_MIGRATION` gate stays as it is). Merge, deploy production, then ship the build.
