# Rust interfaces used by the mobile apps

The iOS and Android builds share the source of `cmux-mobile-link-ffi` and its dependencies.
Android also consumes `cmux-mobile-ffi` from the main Rust workspace. Both workspaces use
UniFFI 0.31.1. The packages have different responsibilities. Keep one implementation of each
rule and generate the wrappers for each language from the corresponding Rust revision.

This is an inventory of source paths and callers. The [parity matrix](ios-parity-matrix.md)
tracks behavior. A packaged symbol establishes availability. A caller, an executed test and a
verified end-to-end flow each need separate evidence.

The [Android build check](../../ci/verify_android_debug.py) reads the contract version
and API checksums UniFFI generates for each language. It rejects a missing or changed
method, a signature mismatch or a different binding version. Run it after building
both debug APKs and the JVM tests with
`python3 -IB ci/verify_android_debug.py cmux-next-android/app/build`.

## Which library ships where

| Library | Swift | Kotlin |
| --- | --- | --- |
| [cmux-mobile-link-ffi](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi) | [CmuxMobileKit](../../cmux-next-ios/CmuxMobileKit/Package.swift) links `Frameworks/CmuxMobileLinkFFI.xcframework` on iOS. Its C module is `CmuxMobileLinkFFIFFI`. The [generated Swift module](../../cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI) is `CmuxMobileLinkFFI`. | [build-link-ffi.sh](../../cmux-next-android/scripts/build-link-ffi.sh) builds `libcmux_mobile_link_ffi.so` and generates `uniffi.cmux_mobile_link_ffi` from the Android library metadata. |
| [cmux-mobile-ffi](../../cmux-tui/crates/cmux-mobile-ffi) | The [workflow](../../.github/workflows/cmux-mobile-ffi.yml) produces Swift bindings. At this revision the shared [package pin](../../Packages/Shared/CmuxMobileFFI/mobile-ffi-pin.json) is empty, the [package](../../Packages/Shared/CmuxMobileFFI/Package.swift) exposes no product and CmuxMobileKit has no dependency on it. | [build-shared-ffi.sh](../../cmux-next-android/scripts/build-shared-ffi.sh) generates `com.cmuxterm.mobile.ffi` and builds `libcmux_mobile_ffi.so`. [RustMobileApi.kt](../../cmux-next-android/app/src/main/java/dev/cmux/android/RustMobileApi.kt) calls the JSON exports directly. |

[build-xcframework.sh](../../cmux-next-ios/rust/scripts/build-xcframework.sh) produces the iOS
link framework and generates its Swift source. Regenerate the Swift file, the Android bindings
and the corresponding native libraries together after changing this interface. Never hand-edit
generated code. Android uses generated Kotlin and shared objects directly. The separate AAR
project in the main Rust workspace exercises its own packaging and Kotlin fixtures.

The [link workspace](../../cmux-next-ios/rust/Cargo.toml) imports the main workspace's
transport, tunnel, egress, remote display, workspace, prediction, focus and window crates by
path. The [client link](../../cmux-next-ios/rust/crates/cmux-mobile-link/Cargo.toml) and
[FFI manifest](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml) define the
client boundary. Workspace membership alone overcounts it. For example, `cmux-mobile-host`
runs on the host and is a development dependency of the binding. The workspace's API schema
and region selection tools also have their own consumers.

## Link and client rules

The [Rust binding sources](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src),
[Swift sources](../../cmux-next-ios/CmuxMobileKit/Sources) and
[Android sources](../../cmux-next-android/app/src/main/java/dev/cmux/android) contain the
following boundaries. Entries that name an export describe the available contract. The final
column identifies behavior that needs its own consumer or verification.

| Contract | Swift and Android touchpoints | Scope and verification |
| --- | --- | --- |
| `LinkHandle`, `ChannelHandle`, `DialCancel`, `connectCancellable` | `FFIMacLink.swift`, `LinkTransport.kt`, `LiveSession.kt` | Rust handles signaling, route selection, multiplexing and channel bytes. Exercise cancellation during dial, route changes, closing during receive and reopening on a new Mac. Verify input, chat, body, list and bulk channel selection. |
| Path, keepalive, prewarm, report, bandwidth, proof and repair events | `NetworkPathMonitor.swift`, `KeepaliveBeat.swift`, `LinkBandwidthTimeline.swift`, `LinkRepairLog.swift`, `LinkTransport.kt` | Android supplies connectivity facts and resets warm state. The Kotlin link observer drives local proof, bandwidth, path and repair samples in `LinkDiagnostics.kt` and `TelemetrySession.kt`. Check opt-out, retirement and reconnect on a real link. |
| `WorkspacesListStore`, `SidebarDocFollower`, `PersonalRowsFollower`, `AcpmuxSplitHandle` | `ArrangementReads.swift`, `FFIMacLink.swift`, `LiveTree.kt`, `WorkspaceProvider.kt`, `AgentConnection.kt` | List ordering, sidebar and personal row deltas, and chat lane splitting have separate contracts. Android uses `AgentHub.kt` to route replies on one Rust split channel per Mac. Kotlin keeps the last applied record number and reads forward after a move. Check revision gaps, snapshot expiry, multiple readers and chat-lane loss. |
| `closeLandingTab`, `terminalChat*`, `linkOpenSide` | `WorkspaceTabsSource+ClosedUnderYou.swift`, `WorkspaceTabsSource+TerminalChat.swift`, `TerminalModel.swift`, Android workspace and terminal routes | Check stable tab identity, closure under the current selection, an ambiguous terminal/chat pair and local versus remote URL handling. The close rule alone covers only one of these decisions. |
| `TerminalPrediction` | `TerminalSurfacePrediction.swift`, Android terminal rendering path | Android `TerminalDisplay.kt` and iOS send input, output and monotonic timestamps to Rust for speculative glyphs. Verify confirmation, rollback and suppression at password prompts and in full-screen programs. |
| `ChiefOrder`, `SendOutbox`, `retryDelayMs` | `ChiefShownChannel.swift`, `ChiefSendOutbox.swift`, `ChiefSession.swift`, `ChiefCloudBackend.swift`, `ChiefSession.kt`, `LiveSession.kt` | Ordering, send retry and delay rules are reusable. Native code owns clocks, persistence, recovery triggers and failure classification. Replay delayed acknowledgments, duplicate delivery, expiry and manual retry. |
| `approvalBytes`, `approvalDigest` | `ApprovalPayload.swift`, `ChiefAnswerPayload.swift`, `IdentityApproval.kt`, `AgentDecision.kt`, `ChiefSession.kt` | Rust joins domain and ordered fields, and hashes canonical answer JSON. Verify the field order for local, peer and Chief signatures separately. |
| `BrowserStream`, `BrowserObserver`, `openBrowser`, `openSurface` | `FFIMacLink.swift`, `StreamSurface.kt`, `StreamWire.kt` | Rust reassembles the media stream. Platform code decodes frames and builds input messages. Verify keyframe recovery, pointer mapping, IME commit and disposal. |
| `vncJson`, screen gestures and screen policy | `ScreenSharingVNCRules.swift`, `CmuxScreenKit`, `StreamTrackpad.kt`, `StreamDesktop.kt`, `StreamInput.kt` | Android calls `vncJson` to translate HID usage codes to keysyms. VNC negotiation, the trackpad state machine and the screen policy API are distinct. The Android demo desktop cannot establish a live VNC session, permissions or control. |
| `classicCleanup*` | `ClassicLeftovers.swift` | The Rust plan targets legacy Apple Keychain entries. Keep it available through the shared binding. Only the Apple adapter can enumerate and remove those entries. |

### Other native entry points

- The [link binding configuration](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/uniffi.toml)
  gives Kotlin the name `disconnect()` for link and browser shutdown. Kotlin `close()` releases
  the wrapper. Channel protocol shutdown takes a code and reason. Cancellation must also
  signal the running Rust dial.
- [android.rs](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/android.rs) takes the
  application context from `LinkTransport.init` for Android certificate verification. The
  link script checks the verifier AAR version and digest. Apple uses its platform trust store.
- [CmuxScreenKit](../../Packages/Shared/CmuxScreenKit) and Android's `StreamTrackpad.kt`
  use the [screen C ABI](../../cmux-tui/crates/cmux-rd-core/include/cmux_screen_kit.h).
  Android uses JNA for trackpad events, deadlines, acceleration and cleanup. Test long press,
  cancellation and multitouch handoff with timestamps.
- Android's `DeepLinks.kt` uses `cmux_deep_link_call` and `cmux_deep_link_free` from the
  [action catalog](../../cmux-tui/crates/cmux-action-catalog/src/ffi.rs) through JNA.
  Swift's `CmuxLink.swift` still has its own grammar. Replay both parsers against the same
  valid, malformed and scoped links.

## Additional mobile FFI exports

| Contract | Source and consumption |
| --- | --- |
| `TerminalSizingEngine`, sizing records, wire conversion | [lib.rs](../../cmux-tui/crates/cmux-mobile-ffi/src/lib.rs) exposes the shared sizing policy and state. Android's `TerminalSession.kt` calls `terminalSizingPolicy` and `terminalSizingStateFromJson`. Check the [sizing fixtures](../../schemas/terminal-sizing/fixtures.json) and the separate [size claim table](../../schemas/terminal-size-claim/table.json). The policy, ownership of a claim and rendering of a measured viewport require separate checks. |
| `OwnershipMirror` | [ownership.rs](../../cmux-tui/crates/cmux-mobile-ffi/src/ownership.rs) mirrors `cmux.wire/1` objects. The [ownership vectors](../../cmux-tui/crates/cmux-mobile-ffi/tests/ownership_vectors.rs) exercise that contract. [cmux-mobile-core](../../cmux-tui/crates/cmux-mobile-core/src) also has `catch_up` and `read_store`. The current FFI does not expose those modules. |
| `screenJson(operation, request)` | [screen.rs](../../cmux-tui/crates/cmux-mobile-ffi/src/screen.rs) dispatches screen policy operations. Android's `StreamWire.kt` and `StreamDesktop.kt` use them for choices including quality and input. |
| `feedPushJson(operation, request)` | [feed_push.rs](../../cmux-tui/crates/cmux-mobile-ffi/src/feed_push.rs) dispatches feed push operations. See `FeedNotificationPolicy.kt`. Delivery, permission, preview redaction and action handling require platform tests. |
| `installAuthJson(operation, request)` | [install_auth.rs](../../cmux-tui/crates/cmux-mobile-ffi/src/install_auth.rs) exposes mint/revoke steps for an installation principal. `now_ms` belongs inside the `step` JSON request. The known profiles are `ios` and `mac`. The Android device test exercises the `ios` profile to check linkage only. Android needs a supported profile before using this flow. |

User sign-in, Mac pairing and approval proofs have separate lifecycles. On iOS,
`PhoneKeys.swift` and `MacPins.swift` own the platform key operations. Android's
`IdentityProof.kt` uses distinct identity and approval keys in Android Keystore.
`IdentityVault.kt` encrypts stored session data with AES-GCM. Debug keys can use the emulator fallback. Verify hardware backing on a release device separately.
Keep private keys, OAuth
credentials and raw peer responses out of the test evidence. APK signing is a separate
distribution step.

## Verification sequence

1. Follow [the Android FFI build guide](../../cmux-next-android/FFI.md) for both libraries.
   The optional source-checked prebuilt artifact covers only `cmux-mobile-ffi`.
   [Gradle](../../cmux-next-android/app/build.gradle.kts) checks generated Kotlin and native
   ELF headers for `arm64-v8a` and `x86_64`. Inspect the APK for all four native entries.
2. Run the [Android device tests](../../cmux-next-android/app/src/androidTest/java/dev/cmux/android)
   including `RustMobileApiTest` and `DeepLinksDeviceTest`. Run the [iOS binding and app
   tests](../../cmux-next-ios/CmuxMobileKit/Tests) with matching generated sources. A host
   SwiftPM test can exercise a Swift fallback when the iOS framework is absent.
3. Compare both apps on the same synthetic data and then on a paired session. Record the
   build revision, ABI, route, device, state and expected effect. Verify disconnect and
   relaunch. Keep demo screenshots separate from live-session evidence.

The [migration recommendations](rust-logic-recommendation.md) identify the remaining
deterministic Swift and Kotlin decisions and estimate the cost of sharing them.
