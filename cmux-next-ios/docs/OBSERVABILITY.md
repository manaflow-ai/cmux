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
UI and network auto-tracing, request breadcrumbs, `sendDefaultPii`, user context, free text. The terminal and chat are
end-to-end encrypted, so nothing that can capture the screen or the wire is on. Breadcrumbs are the connectivity records
(`ConnectivityTelemetry` sink, `ConnectivityRecord.breadcrumb`): fixed vocabulary for everyone; the team's carry the detail the
record has. Scrubbing: `CmuxSentryScrubbing` first (the Mac's scrubber), then `MobileSentryEventGate`, which keeps only an
allowlist and drops the rest (message, `extra`, user, request, other contexts and tags, free-text exception values, source
lines and variables, any breadcrumb that is not the app's). Same audience gate and Share switch as the uplink.

- **Code:** `MobileSentryOptions` / `MobileSentryEventGate` / `MobileSentryRuntime` (`CmuxSentryReporting`, static
  sentry-cocoa on iOS); the start policy and controller `IOSSentry` (`CmuxMobileSentry`); the app calls
  `IOSSentry.shared.launch` first in `CmuxMobileApp.init`. `release` is `cmux-ios@<version>+<build>`, `dist` the build,
  `environment` `dev` (Debug, Demo, Production), `nightly` (TestFlight, cmux INTERNAL) or `production` (App Store); the
  tags `cmux.config` and `cmux.audience` tell builds and audiences apart.
- **DSN:** Info.plist `CmuxSentryDSN`, from the build setting `CMUX_SENTRY_DSN` (project.yml; empty by default). No DSN,
  no Sentry: the SDK is linked and never started. The DSN is never in the repository; the INTERNAL and App Store archive
  workflows read it from the secret `CMUX_IOS_SENTRY_DSN`, a local build from `CMUX_SENTRY_DSN=... xcodebuild ...`.
- **Who runs it** (`IOSSentryPolicy`, with a DSN): Debug and Demo builds always; Production and Release the team's accounts
  only; TestFlight always; App Store the team's accounts, or everyone else when they share diagnostics
  (`TelemetryPreference.appStoreShares()`: their choice, else `appStoreDefaultOn`, which is `false`). The account
  (`RootView`) and the Share switch (`UserDefaults.didChangeNotification`) re-evaluate it: a change starts or stops the SDK
  (`SentrySDK.close()`) at once, with no relaunch. A report an earlier launch left on disk is sent when Sentry next starts.
  Leaving the team forgets the team's breadcrumbs.
- **dSYMs:** `testflight-build.sh` uploads the archive's dSYMs with `sentry-cli debug-files upload` right after the archive
  (in `ios-internal-nightly.yml` and `ios-cmux-testflight.yml`'s archive step), when `SENTRY_AUTH_TOKEN`, `SENTRY_ORG` and
  `SENTRY_PROJECT` are set and `sentry-cli` is on the PATH; otherwise it logs "skipped". A failed upload warns and does not
  fail the build. By hand: `sentry-cli debug-files upload --org ORG --project PROJECT <archive>/dSYMs`. The token lives in
  1Password and the workflow secret, never in the repository.
- **Privacy:** `App/PrivacyInfo.xcprivacy` declares `CrashData`, `PerformanceData` and `OtherDiagnosticData` (not linked,
  no tracking, App Functionality), and sentry-cocoa carries its own manifest. The App Store Connect privacy label must list
  the same three types before `appStoreDefaultOn` is turned on (App Store reports are off until the person shares).

## Adding a field

Edit the kind's catalog (`contract/telemetry/<kind>.json`) and emit it; the backend refuses a key the catalog does not
list. Nothing else in the contract changes.
