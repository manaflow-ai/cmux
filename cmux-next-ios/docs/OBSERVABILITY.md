# iPhone observability

Goal: know remotely, from data, how the iPhone app behaves for the people who run it: whether its link to a Mac is
flaky, where the latency is, and what crashes, hangs or exhausts the phone. Decided 2026-12-04 (Aziz).

- Connectivity, latency, usage and resource metrics go to **Axiom** through the mobile API. Crashes and hangs go to
  **Sentry**. MetricKit feeds the metrics Sentry does not see (exit reasons, CPU and disk-write exceptions, the OS's
  own daily aggregates) into Axiom; its crash and hang reports are ignored.
- No analytics SDK. Sentry is linked for crashes, app hangs and out-of-memory terminations only (see "Sentry").
- **Who sends:** cmux team accounts and TestFlight (cmux INTERNAL) builds always; App Store builds by default, with
  Settings → Help → Diagnostics → Share diagnostics to turn it off. App Store records are anonymous: a random
  per-install id, never the account, fixed vocabulary only. The service decides the audience from the verified
  token; the phone never claims it. Turning the App Store default on waits for the privacy-policy decision
  (PrivacyInfo.xcprivacy, App Store Connect label, review note), so it ships default-off until that lands.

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
| Settings → Help → Diagnostics (Copy Logs, Share diagnostics, diagnostic id) | `CmuxMobileSettings` | settings |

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
  team only). A signed-out or pre-sign-in phone (a crash before sign-in) may send a small anonymous batch, rate
  limited per install id and per IP; the backend PR chooses the proof (App Attest is in `CmuxAppAttest`).
- Response: `202 {accepted, rejected:[{id,reason}]}`. A refused record is not retried; `429`/`5xx` are, with the
  outbox backoff (5 s, 30 s, 2 min, 10 min, then 30 min). `/v1/health` advertises `telemetry-v1` and a
  `telemetry` object `{enabled, sample_every}` that is the remote kill switch and sample-rate dial.
- Server-added fields: `received_at`, `colo`, `audience`, `user_id` (team only), `api_version`, `environment`.
- Time: durations are monotonic on the phone; `at` is the phone clock, `received_at` the timeline to trust.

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

## Sentry

Crashes, app hangs, watchdog and out-of-memory terminations, release health. Off: screenshots, view hierarchy, replay,
UI and network auto-tracing, request breadcrumbs, `sendDefaultPii`, free text. The terminal and chat are end-to-end
encrypted, so nothing that can capture the screen or the wire is on. Breadcrumbs are the connectivity records
(`ConnectivityTelemetry` sink), fixed vocabulary for everyone. Scrubbing: `CmuxSentryScrubbing`. Same audience gate
and Share switch as the uplink. dSYMs upload from the fleet archive.

## Adding a field

Edit the kind's catalog (`contract/telemetry/<kind>.json`) and emit it; the backend refuses a key the catalog does not
list. Nothing else in the contract changes.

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
- **Stream fields** (`bytes`, `freeze_*`, `dropped_frames`, `decoded_fps_p50`, `bitrate_kbps_p50`) are not part of
  this API; the surfaces lane adds them to the same type when it needs them.

What the link lane feeds it:

| Surface | Op | Source |
|---|---|---|
| `link_rtt` | `connect`, `probe` | the round trip a connect measured, and each heartbeat or foreground probe that answered by pong |
| `dial` | the step's name (`signaling_open`, `answer_received`, ...), `total`, `roam_<step>` | the Rust link's step timings, the whole dial (outcome ok, fail or timeout), a network roam's steps |
| `ttu` | `cached_rows`, `link_connected`, `usable`; `link` for a reconnect | `ConnectTimeline` steps measured from the attempt's start; a link that dropped under the phone and came back |

`ttu` populations: `cold` (a launch with no saved workspace list), `warm` (a launch with one), `foreground` (a return
to the front of a running app), `reconnect` (a drop, not a launch). Usable is the first live workspace row on screen
at launch; on a foreground it is also the live tree arriving or the link answering. Never merge populations.

`launch` has one record per attempt: when it reaches usable (`reached_usable`, `ttu_ms`), or when it ends without (the
next attempt begins, or the app leaves the front). `paired_macs` is the Macs the account's team lists; `prev_exit` is
omitted until the resources lane's `app_exit` lands.

`usage_window` comes from `FeatureUsage`: surfaces call `begin`/`end` (or `.tracksFeatureUsage(.files)` on a view),
calls nest and overlap, seconds accrue on foreground time only, and a session is one appearance. Terminal, chat,
browser and gui follow the workspace screen's tab in front (a terminal tab showing its chat face is chat; Screen
Sharing and a phone tab are gui); the Chief and Mac conversation screens are chat too; files are the artifacts browser and previews; voice is the Chief call, its pill and
the agent voice bar. A window closes after 15 minutes of foreground time (at the next `begin` or `end`) and when the
app enters the background, and one with under a second and no session sends nothing.
