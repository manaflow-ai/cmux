# Shared Rust recommendation for the Android parity app

Status: recommendation for the Android clone work on `feat-cmux-next`.

This document separates user-interface work from behavior that must be identical on iOS and Android. It is
based on the current `cmux-next-ios/CmuxMobileKit` source tree, the Rust workspaces already present in this
checkout, and the accepted mobile-Rust plan in `plans/cmux-next/mobile-rust-core.md`.

The Android app should not grow a Kotlin copy of protocol, synchronization, terminal, or authentication
rules. One Rust implementation should be consumed by both apps through generated Swift and Kotlin bindings.
SwiftUI, Jetpack Compose, and operating-system integrations remain native.

## Current baseline

There are currently two mobile Rust seams.

| Seam | Location | Current role | Android risk |
|---|---|---|---|
| Central mobile FFI | `cmux-tui/crates/cmux-mobile-ffi` | UniFFI 0.31 bindings for terminal sizing, ownership mirror, install auth, feed push, and screen rules | This is the right long-term home. The generated Kotlin bindings and AAR path already exist. |
| iOS link FFI | `cmux-next-ios/rust/crates/cmux-mobile-link-ffi` | UniFFI bindings for the iOS link runtime plus workspace list, terminal/chat policy, browser, VNC, outbox, and cleanup rules | Android would otherwise fork this API or build a second static library. |

The first consolidation task is therefore architectural. Move the iOS-link bindings and their pure dependencies
into the central mobile FFI workspace, or make the central FFI the only public facade and have both platform
artifacts build from it. The iOS app can keep a thin compatibility module while migration is in progress, but
logic must not be copied between the two crates.

The iOS kit is large and mostly UI. Approximate source volume in the current tree is shown below. These counts
include view and fixture code, so they are sizing signals rather than a promise to rewrite every line.

| iOS module | Approx. Swift lines | Rust decision |
|---|---:|---|
| `CmuxMobileLive` | 42k | Move protocol reducers, cursors, link policy, and persistence rules. Keep lifecycle orchestration and platform callbacks native. |
| `CmuxMobileAgentChat` | 40k | Move wire decoding, transcript reduction, paging intents, and text shaping contracts. Keep SwiftUI/Compose rows and gestures native. |
| `CmuxMobileShell` | 26k | Keep shell views and navigation chrome native. Move only deep-link parsing and route validation where a wire contract exists. |
| `CmuxMobileWorkspaces` | 24k | Move list document, layout, tab-face, and create/close policy. Keep tab cards, transitions, and drag gestures native. |
| `CmuxMobileTerminal` | 22k | Move terminal protocol, sizing, projection, prediction, find, and selection ranges. Keep Ghostty drawing, IME, and UIKit/Compose input native. |
| `CmuxMobileChief` | 20k | Move conversation reducer, outbox, wire envelopes, and preview parsing. Keep transcript rendering, media, and system permissions native. |
| `CmuxMobileDesign` | 15k | Keep tokens, materials, typography, animation, and platform measurements native. |
| Remaining modules | 40k+ | Classify by contract. Crypto storage, notifications, camera, browser/media, and accessibility stay native. Pure reducers move to Rust. |

## Recommended ownership split

The target API is a single `cmux-mobile-ffi` library with generated Swift and Kotlin bindings. High-volume
terminal frames should eventually use typed records or byte buffers. JSON operation calls are acceptable for
low-rate control and migration APIs, where they make the contract easy to inspect.

| Priority | Behavior to share | Existing Rust | iOS source to retire or thin | Binding shape | Cost | Main risk |
|---|---|---|---|---|---|---|
| P0 | Install-auth state machine, request headers, profile and refusal mapping | `cmux-cloud-config::install_auth`, `cmux-mobile-ffi::install_auth` | `Packages/Shared/CmuxInstallAuthCore`, `CmuxMobileAuth/CmuxMobileAuthModel.swift` glue | `install_auth_json` during migration, then typed `InstallAuthEngine` | S, 1–2 weeks | Keychain/Secure Enclave and Android Keystore must stay outside Rust. |
| P0 | Feed push action and response rules | `cmux-feed-push-core`, `cmux-mobile-ffi::feed_push` | `Packages/Shared/CmuxFeedPushCore`, notification action glue | JSON op facade plus typed action enums | S, 1–2 weeks | APNs and FCM payload delivery remain platform-specific. |
| P0 | Background cursors, bounded wake plan, read-first cache | `cmux-mobile-core::catch_up`, `read_store` | `CmuxMobileLive/WorkspaceSync.swift`, `LiveSnapshotStore.swift`, background refresh glue | `Cursors`, `ReadStore`, callback for filesystem directory | S–M, 2–3 weeks | iOS and Android background quotas differ. Rust must stay sans-I/O except the explicitly bounded store. |
| P0 | Catalog envelopes, operation decoding and object-sync mirror | `cmux-cloud-wire`, `cmux-mobile-core::wire`, `cmux-mobile-ffi::ownership` | `LiveAPI.swift`, `AcpmuxRecords.swift`, `WorkspaceSync.swift`, `AgentChatStore.swift` decoding | Generated records, `OwnershipMirror`, listener callback | M, 3–5 weeks | Schema generation and stale-host compatibility need vector fixtures. |
| P1 | Workspace list document, ordering, grouping and incremental frames | `cmux-mobile-workspaces-list`, `cmux-layout-reducer` | `WorkspacesCollection.swift`, `WorkspacesList.swift`, `WorkspaceListLoad.swift`, `WorkspaceArrangement.swift` | `WorkspacesListStore` and immutable frame records | M, 3–4 weeks | Keep row identifiers and animation hints stable so the native list does not jump. |
| P1 | Workspace create/close/focus and tab-face policy | `cmux-app-workspace-creation`, `cmux-focus-core`, `cmux-window-rules`, existing `terminal_chat` FFI module | `WorkspaceCreation.swift`, `WorkspaceTabsSource*.swift`, `WorkspaceTabPage.swift` | Pure request/decision functions | M, 2–4 weeks | Mac-only capabilities must be represented as refusal values, never hidden Android branches. |
| P1 | Chief and agent conversation reducer, outbox and preview | `cmux-conversation`, `cmux-message-preview`, `cmux-chat-markdown`, `cmux-mobile-link-ffi::send_outbox` | `ChiefSession.swift`, `ChiefWire.swift`, `ChiefSendOutbox.swift`, `AgentChatStore.swift`, `ChatTranscriptRows.swift` | Typed transcript/part records and reducer handle | M–L, 4–7 weeks | Native rendering must preserve unknown parts and links exactly. Markdown drawing remains platform code. |
| P1 | Terminal sizing, find, link checks, predictive echo and projection | `cmux-terminal-sizing`, `cmux-terminal-find`, `cmux-terminal-prediction`, `cmux-terminal-projection`, `cmux-mobile-ffi` sizing facade | `TerminalSizing.swift`, `TerminalFindController.swift`, `TerminalSurfacePrediction.swift`, `DaemonTerminalSession.swift` | Typed engines plus byte/frame callbacks | L, 5–8 weeks | Ghostty and IME are platform surfaces. The host grid/projection contract must be tested cell-by-cell. |
| P1 | Terminal stream protocol and scrollback resume | `cmux-terminal-iface`, `cmux-terminal-client`, `cmux-screen-stream` | `DaemonTerminalEvents.swift`, `TerminalOutputLane.swift`, `AgentCLIHybridFrame.swift` | Framed byte/event stream; no per-cell JSON | L, 6–10 weeks | Backpressure, cancellation, and memory limits on mobile. |
| P2 | Link state machine, reconnect policy, path selection and keepalive | `cmux-mobile-link`, `cmux-wg`, `cmux-transport`, central FFI facade | `LinkMachine.swift`, `LinkController.swift`, `AcpmuxConnection.swift`, `FFIMacLink.swift` | Async UniFFI object with callback streams | L, 8–12 weeks | Existing iOS link FFI is mature but uses Apple egress hooks. Android must supply equivalent callback/platform hooks without a second policy engine. |
| P2 | Screen-sharing protocol and VNC rules | `cmux-rd-screen`, `cmux-vnc`, `cmux-rd-ffi` | `ScreenSharingVNCRules.swift`, `ScreenSharingService.swift` | Typed control/data messages, platform decoder callback | M–L, 4–8 weeks | Video decode, WebRTC and surface lifecycle are native Android/iOS integrations. |
| P2 | Streamed browser control protocol | `cmux-remote-browser`, `cmux-screen-stream`, existing browser FFI module | `RemoteBrowserWire.swift`, `RemoteBrowserPageEvents.swift`, `StreamedBrowserModel.swift` | Typed wire events and bounded frame callbacks | L, 6–10 weeks | WebView/MediaCodec/VideoToolbox behavior differs. Keep policy separate from decode. |
| P3 | Diff parsing, terminal text selection and GitHub reference extraction | `cmux-git`, `cmux-terminal-find`, `cmux-github-refs`, `cmux-chat-markdown` | `CmuxMobileDiff`, `TerminalSelectionController`, `ChatLinkRouter.swift` | Pure text/range functions | M, 3–5 weeks | Unicode grapheme and line-break parity. |
| P3 | Telemetry bucketing and connectivity incident classification | `cmux-connectivity`-adjacent pure crates where available; add a small `cmux-mobile-telemetry-core` only if vectors exist | `ConnectionLedger.swift`, `ConnectionWindow.swift`, `ConnectivityIncidentDetector.swift` | Deterministic event reducer | S–M, 2–3 weeks | Do not move privacy-sensitive upload or OS identifiers into Rust by default. |

## Keep native on both platforms

These areas should remain platform code with shared wire contracts only.

- SwiftUI and Jetpack Compose view trees, layout primitives, animation and materials.
- UIKit and Android input systems, IME composition, haptics, accessibility, dynamic type/font scale and
  VoiceOver/TalkBack semantics.
- Ghostty surface creation and drawing, VideoToolbox/MediaCodec, WebKit/Android WebView and WebRTC surface
  ownership.
- Keychain/Secure Enclave, Android Keystore, App Attest/Play Integrity and encrypted preference stores. Rust
  receives signer/key-value callbacks and never sees private key bytes.
- APNs/FCM registration and notification extensions/services, camera, microphone, Photos/media pickers and
  background-task registration.
- Stack Auth provider UI, browser-based OAuth presentation and OS permission prompts.

## Consolidation plan

1. Make `cmux-tui/crates/cmux-mobile-ffi` the only mobile binding facade. Fold the pure modules currently
   exposed from `cmux-next-ios/rust/crates/cmux-mobile-link-ffi` into that facade in small slices. The old
   Swift module may re-export generated names during the transition.
2. Add generated Swift and Kotlin bindings plus the same fixture corpus to every new facade. Build one iOS
   XCFramework and one Android AAR from the same Rust commit. Never add a Kotlin implementation to make a
   failing fixture pass.
3. Migrate P0 reducers first and delete their Swift twins in the same change. Keep the iOS and Android apps
   on the same operation names and schema version.
4. Migrate P1 workspace, conversation and terminal policy. Add Android Compose adapters that render Rust
   snapshots and apply deltas, without reducing whole lists in Kotlin.
5. Migrate P2 transport and media protocol last. Keep the current iOS link behavior while the Android
   platform callbacks are introduced, then remove the old iOS-only workspace once both artifacts pass.
6. Gate each slice with shared Rust vectors, Swift binding tests, Kotlin/JVM binding tests and one real iOS
   plus Android emulator flow. The parity matrix is green only when both platforms pass the same fixture.

## Binding and performance rules

- One Rust crate set and one versioned wire schema. iOS and Android artifacts may differ only in platform
  callbacks and linker packaging.
- State machines are event-driven. No polling loops or sleeps are used for synchronization.
- Long-lived handles are explicit UniFFI objects. Listener callbacks carry immutable snapshots or deltas and
  are safe to discard after cancellation.
- High-rate terminal and video data uses byte buffers or typed frames. JSON is reserved for low-rate policy,
  diagnostics and migration compatibility.
- Every operation has invalid-input, stale-peer, offline, reconnect and cancellation behavior in a shared
  fixture. Unknown wire values must round-trip as an `Unknown` case or opaque JSON.
- Rust owns no UI timing, text measurement or platform permission decision. It reports a reason and an effect,
  then the native shell performs that effect.

## Recommended first implementation slice

For the Android clone, start with the existing central FFI rather than expanding the iOS-only link crate.
Bind `cmux-mobile-core` ownership and catch-up, install auth, feed push, workspace list and terminal sizing.
This gives Android real parity in sign-in/session restoration, list updates, notification actions, workspace
ordering and terminal grid policy before the more expensive transport and Ghostty work begins. It also makes
the first Android screenshots meaningful because they exercise the same state transitions as iOS.

No product-code extraction is made by this recommendation alone. The current duplicate binding workspaces and
the absence of a pinned Android consumer are architectural blockers that should be resolved before adding
another platform-specific implementation.
