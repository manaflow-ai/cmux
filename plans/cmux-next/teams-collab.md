# Teams & Multiplayer Collaboration (`CmuxNextCollab`)

Status: isolated opt-in Labs module (`labs.teamsCollab`, off by default).

## Scope and invariants

- **Off by default**: gated by `labs.teamsCollab` (`false` in `schemas/settings/source/labs.json`, refused to agents via `schemas/settings/source/agent-policy/labs.teamsCollab.json`).
- **Zero traffic while off**: `CollabService`, `CollabStore`, `CollabHTTPClient`, and `CollabRoomSocket` perform zero HTTP requests and zero WebSocket connections until explicitly enabled.
- **No Classic changes**: untouched Classic, existing local/offline workspaces, and non-collaboration remote workspaces.
- **Explicit remote workspace sharing only**: `CollabPrivacyGuard` filters out all local workspaces (`locality == .local`, `machineID == "local"`, `local_*` IDs) and refuses before egress. Local workspaces remain private on this Mac.
- **No implicit terminal/input access or path/secret leaks**: sharing grants access strictly to `/v1/collab` channels, messages, presence, and opaque collaboration metadata (`resource_id`, `operation`, `selection`). Outbound payloads containing forbidden terminal/input/output/env/credential fields, local paths, or secrets are rejected client-side and server-side.
- **Wire contract**: implements `~/Documents/cmux-teams-dec18/contract.md` (`/v1/collab` JSON HTTP + WebSocket v1 `hello`/`event`/`ack`/`presence`/`revoked`, close code `1008`, `after=<seq>` cursor backfill, idempotency keys and `409 collab.idempotency_conflict`).

## Architecture

- `Packages/macOS/CmuxNext/Sources/CmuxNextCollab/` — self-contained SwiftPM module (`layer: ui`, `mixes: [service, domain]` in `plans/cmux-next/architecture-layers.json`).
  - `Model/` — value types (`CollabTeam`, `CollabChannel`, `CollabSharedWorkspace`, `CollabWorkspaceShare`, `CollabPresenceMember`, `CollabChannelEvent`, `CollabError`).
  - `Security/CollabPrivacyGuard.swift` — local-private invariant, payload size (32 KiB) and forbidden field/path/secret rejection.
  - `Network/` — `CollabWireCodec`, `CollabHTTPClient` (`actor`), `URLSessionCollabSocketConnector` (`CmuxEgress`), `CollabRoomSocket` (`Backoff` reconnect with `after=<seq>` and terminal `1008` revocation stop).
  - `State/` — pure `CollabState` (`flatTeamChannels`) and deterministic `CollabStateReducer`.
  - `Store/` — `CollabAppBridge` protocol and `@MainActor @Observable CollabStore`.
  - `Host/` — `CollabHost` (settings/auth observation, gated actions, view hosting) and `CollabControl` (`#if DEBUG || CMUX_BENCH_HOOKS` `debug.collab` route).
  - `Views/` — pure AppKit (`emil-ui-polish`, `Palette`, `Typography`, `ChromeHover`, `appearance.borders = none`, light & dark): `CollabChromeControls`, `CollabTeamRailView`, `CollabNavigationColumnView`, `CollabNavRowView`, `CollabStageHeaderView`, `CollabTimelineView`, `CollabComposerView`, `CollabShareSheetView`, `CollabSurfaceView`.
  - `Resources/Localizable.xcstrings` — translated across all 9 required macOS locales.
- Single App wiring hook in `Packages/macOS/CmuxNext/Sources/CmuxNextApp/RemoteView/RemoteViewDebugMethods.swift` marked `// [Collab]` (zero new files in `CmuxNextApp`).
- `Packages/macOS/CmuxNext/Tests/CmuxNextCollabTests/` — independent unit tests (isolation/zero-traffic, privacy/local-private, codec/reducer, light/dark UI smoke), synthetic contract-shape tests (`CollabContractFixturesTests` + `Fixtures/collab-contract-fixtures.json`), and full multi-user contract proof suite (`CollabContractProofTests`).
- `Packages/macOS/CmuxNext/Tests/CmuxNextCollabLiveRouterTests/` — separate live router-capture check requiring actual `router-captured.json` from Astra via `CMUX_COLLAB_ROUTER_CAPTURED_PATH` with verified non-synthetic provenance and zero fallback.

## Complete Removal Steps

To delete this feature cleanly in a single commit without affecting Classic, local/offline, or remote workspaces:

1. Delete module sources and tests:
   - `Packages/macOS/CmuxNext/Sources/CmuxNextCollab/`
   - `Packages/macOS/CmuxNext/Tests/CmuxNextCollabTests/`
   - `Packages/macOS/CmuxNext/Tests/CmuxNextCollabLiveRouterTests/`
2. Remove the single `// [Collab]` hook block (and `import CmuxNextCollab`) from:
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/RemoteView/RemoteViewDebugMethods.swift`
3. Remove `CmuxNextCollab` from `CmuxNextApp`'s dependencies, remove the `CmuxNextCollab`, `CmuxNextCollabTests`, and `CmuxNextCollabLiveRouterTests` targets from `Packages/macOS/CmuxNext/Package.swift`, and remove `"CmuxNextCollab"` from `plans/cmux-next/architecture-layers.json`.
4. Retire settings keys `labs.teamsCollab` and `labs.teamsCollabURL`:
   - Remove both entries from `schemas/settings/source/labs.json`, delete `schemas/settings/source/agent-policy/labs.teamsCollab*.json` and `Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/settings.labs.teamsCollab*.xcstrings`, add both keys to `schemas/settings/retired-keys.json`, and run `python3 scripts/cmux-next/linux-exports/export.py` + `python3 scripts/cmux-next/gen-settings-sources.py --check`.
5. Delete `plans/cmux-next/teams-collab.md` and `cmux-next-ios/verify/parity-mac/2026-12-18-teams-collab.md`.
