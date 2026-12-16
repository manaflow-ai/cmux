# Android parity Rust and binding inventory

This inventory is a source-of-truth map for making `cmux-next-android` a peer of
`cmux-next-ios`. It was derived from the checked-in iOS package, the Rust
workspaces and the Android AAR workflow. The Android app must consume these
Rust contracts. It must not reimplement protocol, parsing, synchronization,
terminal sizing, auth-token, or retry decisions in Kotlin.

## Current architecture

There are three relevant Rust surfaces today.

| Surface | Location | What is already shared | Binding status |
| --- | --- | --- | --- |
| Mobile core | `cmux-tui/crates/cmux-mobile-core` | `cmux.wire/1` object mirror, read-first store, background delta catch-up, terminal sizing re-export | Sans-I/O Rust. Bound by `cmux-mobile-ffi`. |
| Mobile FFI | `cmux-tui/crates/cmux-mobile-ffi` | Terminal sizing object and wire records, ownership mirror, screen stream JSON reducer, feed push JSON reducer, install-auth JSON step machine | `staticlib` for Apple and `cdylib` for Android. Existing CI generates Swift and Kotlin bindings and tests an AAR. |
| iOS link | `cmux-next-ios/rust/crates/cmux-mobile-link` plus `cmux-mobile-link-ffi` | WebRTC/WireGuard/Tailnet/relay link, channels, bandwidth/keepalive, browser stream, VNC, workspaces list, terminal/chat rules, outbox, API client | UniFFI Swift bindings are generated in the iOS build. The crate has no Android AAR integration yet. |

The Rust iOS workspace is `cmux-next-ios/rust/Cargo.toml`. It owns
`cmux-mobile-api`, `cmux-mobile-host`, `cmux-mobile-link`, and
`cmux-mobile-link-ffi`, and directly reuses shared `cmux-tui` crates. The
`cmux-tui/crates/cmux-mobile-ffi/android` Gradle project is the existing
reference for Android packaging.

## Binding pipeline

The existing Android FFI workflow is authoritative and should be extended,
not replaced.

1. Build the host library from `cmux-tui`.

   ```sh
   cd cmux-tui
   cargo build --locked -p cmux-mobile-ffi --lib
   ```

2. Generate Kotlin from the same library with UniFFI 0.31.1.

   ```sh
   cargo run --locked -p cmux-mobile-ffi --features bindgen \
     --bin uniffi-bindgen -- generate \
     --library target/debug/libcmux_mobile_ffi.so \
     --language kotlin --no-format --out-dir "$OUT/uniffi-kotlin"
   ```

3. Build `arm64-v8a` and `x86_64` shared objects using `cargo-ndk`, platform
   24, NDK r27c. The existing workflow uses cargo-ndk 3.5.4 and Gradle 8.13.

   ```sh
   cargo ndk -t arm64-v8a -t x86_64 --platform 24 -o "$OUT/jniLibs" \
     build --locked --release -p cmux-mobile-ffi --lib
   ```

4. Pass generated Kotlin and JNI directories to
   `cmux-tui/crates/cmux-mobile-ffi/android`, then run
   `:ffi:testDebugUnitTest :ffi:assembleRelease`. The resulting
   `ffi-release.aar` is the artifact that `cmux-next-android` should consume.

The source of this pipeline is `.github/workflows/cmux-mobile-ffi.yml`,
Android job, and `cmux-tui/crates/cmux-mobile-ffi/android/ffi/build.gradle.kts`.
The app should use a SHA-pinned AAR produced from the same commit as the Rust
source, or include the generated binding project in a controlled build. It
must never check in a Kotlin binding generated from a different Rust commit.

## Shared contract map

| Behavior | Rust authority | Kotlin/Swift boundary | Required parity proof |
| --- | --- | --- | --- |
| Terminal grid selection (`latest`, `smallest`, `largest`, `priority`, `fixed`) | `cmux-terminal-sizing` through `cmux-mobile-core::sizing` | `TerminalSizingEngine`, `TerminalSizingPolicy`, `TerminalSizingState` | `schemas/terminal-sizing/fixtures.json`, Rust tests, Swift fixture tests, Kotlin fixture tests |
| Terminal device identity and size ownership | `cmux-terminal-sizing` and `cmux-mobile-ffi` | `TerminalSizingParticipant`, `TerminalSizingParticipantState` | Same fixture corpus and generation monotonicity checks |
| `cmux.wire/1` stream and object ownership | `cmux-cloud-wire`, `cmux-mobile-core::wire`, `ownership.rs` | `OwnershipMirror` and records | `cmux-mobile-ffi/tests/ownership_vectors.rs`, Kotlin equivalent |
| Screen stream state/delta operations | `cmux-rd-screen` through `screen_json` | `screenJson(operation, request)` | `screen_tests.rs`, screen fixture replay on both platforms |
| Feed push and notification reduction | `cmux-feed-push-core` through `feed_push_json` | `feedPushJson(operation, request)` | `feed_push_tests.rs`, event replay and redaction checks |
| Cloud install auth token mint/revoke step machine | `cmux-cloud-config` through `install_auth_json` | `installAuthJson(operation, request, now)` | `install_auth_tests.rs`, signature/JWT fixture vectors |
| Link transport and route choice | `cmux-mobile-link` | `LinkHandle`, `ChannelHandle`, `connect*`, `LinkEvent` | Link loopback, roaming, corporate-network, relay and seeded-secret tests |
| Link API discovery and strict request checking | `cmux-mobile-api` | JSON API document, digest, list/describe/check | `phone-api.json` and compat rules. Unknown request fields fail. Unknown response fields are ignored. |
| Workspaces list paging/diff/reordering | `cmux-mobile-workspaces-list` via `cmux-mobile-link-ffi::workspaces_list` | `WorkspacesListStore`, `ListFrame`, `ListStructure` | `workspaces_list_tests.rs`, snapshot and move vectors |
| Terminal/chat tab choice and close focus | `terminal_chat.rs`, `close_landing.rs`, `cmux-window-rules`, `cmux-focus-core` | records/enums and pure functions | Rust unit tests, iOS parity fixtures, Kotlin replay |
| Terminal predictive echo | `cmux-terminal-prediction` via `terminal_prediction.rs` | `TerminalPrediction` and `PredictionLayout` | prediction latency and exact glyph vectors |
| Chat send outbox and bounded retry | `send_outbox.rs` | `SendOutbox`, `OutboxPlan`, `SendFailure` | retry-delay vectors, offline/reconnect and duplicate suppression |
| Browser/VNC streams | `browser.rs`, `vnc.rs`, `cmux-rd-*`, `cmux-vnc` | `BrowserStream`, observer callbacks, `vncJson` | browser frame/key/mouse/close and VNC request vectors |
| API event envelopes and host capabilities | `cmux-mobile-api` and `cmux-mobile-host` | JSON transport adapter | Contract digest, capability gating and version-compat tests |

`cmux-mobile-link-ffi` is currently an iOS-facing crate, but its public
UniFFI types are platform-neutral records, enums, async objects, and callback
interfaces. The next step is to add an Android build target/AAR for this same
crate or fold the relevant exports into the existing `cmux-mobile-ffi` crate.
There must be one Rust implementation and one generated Kotlin surface. Do
not make an `android-link` fork.

## iOS Swift logic that must not be duplicated in Kotlin

The following source areas contain deterministic state, protocol, parsing, or
retry policy. Move them into an existing Rust crate or add a Rust module before
wiring the Android UI.

| iOS source area | Examples | Destination and boundary |
| --- | --- | --- |
| `CmuxMobileModel` | account/session state, workspace and tab snapshots, selection, persistence keys | `cmux-mobile-core` reducers and `cmux.wire/1` records. Swift/Kotlin retain only observable adapters. |
| `CmuxMobileRealtime` | event stream, reconnect/catch-up cursor, lifecycle buffering | `cmux-mobile-core::catch_up` plus a platform-neutral event pump. Native layers provide sockets and app lifecycle. |
| `CmuxMobileTransport` | link state, route labels, keepalive, deadline, deflate framing, upload pacing | `cmux-mobile-link` and `cmux-mobile-link-ffi`; native layers provide network path and secure storage hooks. |
| `CmuxMobileTerminal` | terminal byte/event decoding, scrollback window, size claims, fit-to-phone, keyboard input policy | terminal protocol/sizing crates and `cmux-mobile-ffi`; native layers render cells and own IME/accessibility. |
| `CmuxMobileBrowserStream` | Annex-B/frame parsing, remote page events, key/mouse wire messages | `cmux-rd-*` and a new browser-stream protocol module if a function is still Swift-only. Native layers decode/display video. |
| `CmuxMobileAgentChat` and `CmuxMobileChief` | JSON envelope decode, transcript pagination, diff/plan/tool state, send queue, cloud/local event merge | `cmux-mobile-api`, `cmux-mobile-core`, and `cmux-mobile-link-ffi`. UI keeps layout and text composition only. |
| `CmuxMobileWorkspaces` and `CmuxMobileFeed` | list snapshots, pagination, row identity, unread/read markers, feed push reduction | `cmux-mobile-workspaces-list`, `cmux-mobile-core`, `cmux-mobile-ffi::feed_push`. |
| `CmuxMobileAuth` | auth state transitions and install/revoke request payloads | `cmux-mobile-ffi::install_auth` and a small auth state reducer. Keychain/OAuth SDK calls stay native. |
| `CmuxMobileArtifacts` | upload chunking/resume and preview metadata | `cmux-mobile-link` upload state machine. File picker, filesystem and media preview remain native. |
| `CmuxMobileSettings` | validated setting values, defaults, migrations, feature compatibility | Rust schema/reducer shared with Mac. Swift/Kotlin expose controls and persistence adapters. |
| `CmuxMobileOnboarding` and `CmuxMobileScreenSharing` | pairing state machine, QR/code validation, approval transitions | `cmux-mobile-host-core`/`cmux-mobile-link`; camera, QR renderer, and OS permission prompts remain native. |

The UI-only areas can remain in platform code. This includes SwiftUI versus
Compose layout, navigation stacks, animation, accessibility semantics, Android
back handling, iOS scene phases, Keychain/Keystore calls, Apple/Google auth
SDKs, Photos/Camera pickers, AVFoundation/MediaCodec, and OS notification
registration. Platform code should translate those effects into the Rust
records/events rather than decide protocol behavior.

## Android integration order

1. Consume the existing `cmux-mobile-ffi` AAR for terminal sizing, ownership,
screen, feed, and install-auth. Delete Kotlin reducers that duplicate these
functions.
2. Add Kotlin bindings for `cmux-mobile-link-ffi` from the same Rust commit.
Start with `Transport`, `LinkEvent`, `connectWithOptions`, channel send/receive,
workspaces list, terminal/chat, and outbox. Keep callback delivery on a
coroutine dispatcher and close every UniFFI object from a lifecycle owner.
3. Add `cmux-mobile-api` discovery and strict request validation at the one
   channel adapter. Cache the digest and invalidate cached descriptions when it
   changes.
4. Replace mock Android models with `cmux-mobile-core` wire records and the
   read-first store. The UI should render state snapshots and send intents.
5. Add browser, VNC, artifact upload, and cloud/Chief surfaces, each guarded by
   a capability from `api list` and covered by a fixture replay.

## Test matrix for shared Rust

Run these at the Rust source commit before publishing an AAR.

```sh
cd cmux-tui
cargo fmt --check -p cmux-terminal-sizing -p cmux-mobile-core -p cmux-mobile-ffi
cargo clippy --locked -p cmux-terminal-sizing -p cmux-mobile-core -p cmux-mobile-ffi --all-targets -- -D warnings
cargo test --locked -p cmux-terminal-sizing -p cmux-mobile-core -p cmux-mobile-ffi -p cmux-cloud-wire
```

For the iOS link workspace, run the focused Rust tests before generating the
Android library.

```sh
cd cmux-next-ios/rust
cargo test --locked -p cmux-mobile-link
cargo test --locked -p cmux-mobile-link-ffi
cargo test --locked -p cmux-mobile-host
cargo test --locked -p cmux-mobile-api
```

The Android binding gate is the existing Gradle invocation below. The Kotlin
fixture tests must be expanded to cover every generated object used by the
app, not only terminal sizing.

```sh
cd cmux-tui/crates/cmux-mobile-ffi/android
gradle --no-daemon --stacktrace \
  -PuniffiKotlinDir="$OUT/uniffi-kotlin" \
  -PjniLibsDir="$OUT/jniLibs" \
  -PhostLibDir="$ROOT/cmux-tui/target/debug" \
  -PsizingFixtures="$ROOT/schemas/terminal-sizing/fixtures.json" \
  :ffi:testDebugUnitTest :ffi:assembleRelease
```

For each fixture family, compare Swift and Kotlin JSON/state outputs against
Rust golden vectors. A green Android compile alone is insufficient because it
can still hide a protocol fork.

## Known gaps and acceptance criteria

* `cmux-next-android` currently has a mock-data Compose shell and does not
  consume an AAR. Acceptance requires a real AAR dependency or a reproducible
  generated-binding step in its build.
* The existing `cmux-mobile-ffi` Android AAR covers only a subset of the iOS
  link. Full parity requires Android artifacts for the `cmux-mobile-link-ffi`
  exports or an equivalent single merged crate. The Kotlin API names must be
  generated from the same Rust source as Swift.
* The iOS link uses callback interfaces and async UniFFI objects. Android must
  test callback lifetime, cancellation, and coroutine cancellation. A dropped
  Activity must close/cancel the link and all channel handles.
* Device-only cryptography/storage and media APIs stay native behind explicit
  traits. No secret or private key crosses logs, fixtures, or generated source.
* The final parity matrix must mark each screen and state as `shared-contract`,
  `platform-rendered`, or `blocked`, with a Rust fixture/test reference for
  every `shared-contract` row.
