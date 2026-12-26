# Map of the repository

One line per top-level directory, grouped by area. Deeper maps (purpose, entry points, most-changed files, owners and
tests per directory) are generated per commit rather than committed, so they never conflict.
`scripts/check_top_level_map.py` fails a change that adds or removes a top-level directory without its line here.

## The NEXT app and its daemon

- `cmux-tui/` The Rust workspace: the terminal daemon, acpmux (the agent session host), the `cmux` CLI and most new logic. [README](cmux-tui/README.md)
- `webviews/` The React bundle for the app's web UI: the agent chat pane, the diff and Markdown viewers, the sidebar and other pages.
- `Packages/` Swift packages: `macOS/` is the Mac app's (`CmuxNext` is the app itself), `iOS/` the iPhone app's, `Shared/` both.
- `App/` The Mac app's entry point (`main.swift`).
- `Native/` Native code the Mac app ships beside its Swift: `DiffSidecar/` (`cmux-diff-sidecar`, the diff viewer's backend command) and `OptChat/`.
- `Resources/` The Mac app bundle's resources: Ghostty's, themes, shell integration, terminfo, the Markdown viewer.
- `Prototypes/` Debug-only SwiftUI hosts for app chrome (`UiLayerHost`, `ViewShell`).
- `cmux.xcodeproj/` The Mac app's Xcode project.
- `cmux.xcworkspace/` The Mac app's Xcode workspace.
- `AppIcon.icon/` The app icon.
- `AppIcon-Debug.icon/` The Debug channel app icon.
- `AppIcon-Nightly.icon/` The Nightly channel app icon.
- `AppIcon-RC.icon/` The release-candidate app icon.
- `Assets.xcassets/` The app icon sets for each channel (Debug, Nightly, RC).
- `ghostty-next/` Submodule: the Ghostty terminal engine cmux NEXT builds.
- `ghostty/` Submodule: the Ghostty terminal engine of the classic app.
- `first-party-apps/` Official cmux apps built on the app platform with only the public app API.
- `samples/` Sample cmux apps (`cmux-app.json` + `src/main.ts` each).
- `examples/` Customization examples: looks, extensions, setups, theme packs, demos.
- `schemas/` JSON schemas: settings, control plane, theme, deeplinks, terminal corpus and more.
- `persisted-formats/` The on-disk formats the apps keep (`formats.toml`): conversation history, paired-Mac store, diagnostic report.

## Mobile, browser and other clients

- `cmux-next-ios/` The iPhone app. [CLAUDE.md](cmux-next-ios/CLAUDE.md)
- `ios/` The retired classic iOS app.
- `cmux-next-android/` The Android twin of `cmux-next-ios/` (Kotlin, Jetpack Compose).
- `cmux-next-exact/` A cmux mobile app built with Exact, on mock data.
- `cmux-browser/` cmux Browser: Chromium web surfaces with Ghostty terminal frontends backed by the cmux TUI process.
- `cmux-screen/` Screen streaming in Rust: this computer's screen to a cmux viewer.
- `agent-chat/` The web chat surface of cmux's "UI mode", rendered in the browser surface.
- `mux/` The local mux for cmux-next Home: a Bun process, a client of the daemon's local conversation API.
- `clients/` Client libraries (`ts/cloud`).
- `daemon/` `remote/`: the Go remote daemon for `cmux ssh` bootstrap, capability negotiation and remote proxy RPC.
- `vault/` `cmux-vault`: finds local coding-agent transcripts and syncs them to cmux Vault storage.

## Cloud and web

- `web/` The cmux.com Next.js site and its Cloud routes (Business Source License).
- `backend/` Cloud backend code still here; new backend code goes to the private cmux-platform repo. [AGENTS.md](backend/AGENTS.md)
- `cloud-ts/` An experimental TypeScript implementation of cmux Cloud. [DESIGN.md](cloud-ts/DESIGN.md)
- `workers/` Cloudflare Workers: `cmux-vm`, `iroh-v2`, `device-hub`, `presence`, `cmux-actions`, CI and fleet artifacts.
- `services/` Small services: `conversation-sim` (a fake remote chat service), `iroh-relay-minter`.
- `server/` A Linux server prototype.
- `libs/` Shared libraries: `integrations-core` (integration ingestion and per-tool policy), `svix-webhook`, `vm-instance-identity`.
- `images/` VM image definitions (`cmux-vm/`).
- `deploy/` Helm charts.
- `config/` Build and network config: the Iroh relay policy, network, vite-plus.

## Tooling, tests and CI

- `scripts/` Build, CI and repo tooling, mostly Python and shell. [scripts/AGENTS.md](scripts/AGENTS.md)
- `tests/` Python and shell tests for `scripts/`, workflows and repo rules. Most run on Linux.
- `tests_v2/` Python tests that drive a running app over its socket (`cmux.py`).
- `ci/` The CI step table (`steps.toml`, `steps.d/`), required checks and `ci/run`.
- `evals/` Eval harnesses: `best-of-n/`, `computer-use/`.
- `experiments/` Demos: `cmux-vnc-ios` (VNC streaming in a future iOS app), `voice-room`.
- `capture-scratch/` Replay capture inputs.
- `homebrew-cmux/` Submodule: the Homebrew tap.
- `vendor/` Vendored code: the Stack Auth Swift SDK prerelease, mediaremote-adapter.
- `.github/` Workflows, actions and the files that register them. [AGENTS.md](.github/AGENTS.md)

## Docs, plans and design

- `docs/` Design notes and how-tos; `docs/ci/` is the CI handbook. [start here](docs/start-here.md)
- `plans/` Specs and plans; `plans/cmux-next/` holds the product spec and code patterns.
- `skills/` Task instructions for agents, one folder per area. [README](skills/README.md)
- `release-notes/` Curated release-note highlights (`next/`).
- `design/` Design notes, icons, agent icons and visual galleries.
- `art/` Art images and their `manifest.json`.
- `markdown-obsidian-parity/` Screenshots of Markdown rendering against Obsidian.

## Agent and tool config

- `.claude/` Claude Code settings, commands and skills for this repo.
- `.agents/` Agent skills, as tools that read `.agents/skills` find them.
- `.codex/` Codex hooks.
- `.cmux/` cmux's own workspace setup for this repo.
- `.greptile/` Greptile review config and rules.
- `.cargo/` Cargo config for the repo's Rust builds.
- `.asc/` App Store Connect workflow config.
- `.lane-notes/` A lane's baseline note.
