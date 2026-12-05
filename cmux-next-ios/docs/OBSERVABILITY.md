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
- **Not wired yet:** the hub's liveness verdict (`mac_asleep`, `mac_offline`) is a service-side judgement on the
  phone's incident report; the phone has no way to read it. `ConnectionLedger.macLiveness` takes it and re-judges,
  but until the service sends it a Mac that slept counts as `down_*`, not `excused_mac_asleep`.

## Sentry

Crashes, app hangs, watchdog and out-of-memory terminations, release health. Off: screenshots, view hierarchy, replay,
UI and network auto-tracing, request breadcrumbs, `sendDefaultPii`, free text. The terminal and chat are end-to-end
encrypted, so nothing that can capture the screen or the wire is on. Breadcrumbs are the connectivity records
(`ConnectivityTelemetry` sink), fixed vocabulary for everyone. Scrubbing: `CmuxSentryScrubbing`. Same audience gate
and Share switch as the uplink. dSYMs upload from the fleet archive.

## Adding a field

Edit the kind's catalog (`contract/telemetry/<kind>.json`) and emit it; the backend refuses a key the catalog does not
list. Nothing else in the contract changes.
