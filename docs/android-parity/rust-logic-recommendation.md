# What else to share between Swift and Kotlin

Keep deterministic decisions in the existing Rust crates. Let each app own its views,
permissions, secure key operations and execution of I/O. Use the [binding inventory](rust-binding-inventory.md)
to choose an existing interface before adding one. The two libraries can ship independently
as long as each behavior has one implementation and both apps exercise the same contract.

## Small changes in this branch

**Chief retry delays.** The [Rust outbox](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/send_outbox.rs)
already exports `retryDelayMs`. The iOS [Chief adapter](../../cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/ChiefSendOutbox.swift)
now uses it for engine refresh and cloud reconnect. Android's [Chief session](../../cmux-next-android/app/src/main/java/dev/cmux/android/ChiefSession.kt)
also calls it. The adapter keeps the original difference between engine and cloud retry
numbering. For failure counts 1 through 6 the intended delays in seconds are

| Caller | 1 | 2 | 3 | 4 | 5 | 6 and later |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Rust outbox and iOS engine | 2 | 4 | 8 | 16 | 30 | 30 |
| iOS cloud reconnect | 1 | 2 | 4 | 8 | 16 | 30 |

The clock, reset conditions, error classification and first cloud retry remain with each
session. The non-iOS SwiftPM host has a fallback because it lacks the iOS framework.
Compare the [Swift recovery tests](../../cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileChiefTests/ChiefFailureTests.swift)
and [Rust outbox tests](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/send_outbox_tests.rs).
Also test losing connectivity after a send and receiving its acknowledgment on a new link.
A correct delay alone cannot detect a double send.

**Canonical approval bytes.** The [Rust approval module](../../cmux-next-ios/rust/crates/cmux-mobile-link/src/approval.rs)
owns UTF-8 key ordering, JSON escaping, number formatting, SHA-256 and NUL-delimited field
joining. The Mac verifier and the [UniFFI exports](../../cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/approval.rs)
use this code. [ApprovalPayload.swift](../../cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/ApprovalPayload.swift),
[ChiefAnswerPayload.swift](../../cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/ChiefAnswerPayload.swift)
and [IdentityApproval.kt](../../cmux-next-android/app/src/main/java/dev/cmux/android/IdentityApproval.kt)
use the exports for valid wire JSON with the bindings present. JSON null means an empty
answer field. Malformed JSON returns no digest. Swift retains a fallback for hosts without
the binding and values outside the wire format.

The apps still choose the domain, field order, peer identity and which options may be
signed. They must use the exact answer representation sent on the wire. Test different
numeric spellings, non-ASCII keys, control characters, empty fields, changed challenges
and an account change during signing. Compare message bytes and signature verification.
Two valid P-256 signatures need not be identical. Use the [Swift approval vectors](../../cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests/ApprovalTests.swift)
and the [Android identity tests](../../cmux-next-android/app/src/test/java/dev/cmux/android)
with synthetic keys and challenges.

Both changes target small functions that have independent expected outputs. Neither
requires replacing the transport, renderer or storage system. The [parity matrix](ios-parity-matrix.md)
should record the actual device results and any missing evidence.

## Next extractions and cost

Estimates are engineer-days for one developer familiar with the existing clients. Each range
includes a Rust change or reuse of an export, generated bindings where necessary, both
native adapters, shared fixtures and one integration pass. The low end assumes compatible
wire versions. The high end allows for one compatibility path and replay of stale data.
These are planning estimates. They exclude service rollout, release signing, account
provisioning and an exhaustive visual matrix. Several rows use the same tests, so adding
the ranges would count some work twice.

### First decisions to centralize

| Work and existing seam | Proposed change | Cost and risk | Acceptance criterion |
| --- | --- | --- | --- |
| Access-token expiry and refresh in [AccessTokenExpiry.swift](../../cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/AccessTokenExpiry.swift), `CmuxMobileAuthModel.swift`, [IdentityProtocol.kt](../../cmux-next-android/app/src/main/java/dev/cmux/android/IdentityProtocol.kt) | Expose a pure decision for cached-token reuse, refresh, waiting and definitive revocation. Supply current time, parsed provider error and a policy for each caller. Keep the in-flight exchange and storage native. | 2–4 days, medium. Both clients require more than 60 seconds at launch. Renewal uses a 60–120 second lead capped at half the token lifetime with a 20-second floor. | Check 59, 60 and 61 seconds remaining, a short lifetime, malformed or missing expiry, clock skew, retry headers, a transient failure and a rejected refresh. A local expiry check cannot authenticate a token. |
| Link parsing in `CmuxLink.swift`, `DeepLinks.kt` and `DeepLinksInvite.kt` | Bind the existing [deep-link catalog](../../cmux-tui/crates/cmux-action-catalog/src/deep_link) to Swift. Return a typed destination, scope and rejection reason. Keep platform URL dispatch native. | 2–3 days, medium. Launching the wrong resource can cross accounts. | Replay the [Android catalog tests](../../cmux-next-android/app/src/androidTest/java/dev/cmux/android/DeepLinksDeviceTest.kt) through Swift. Cover duplicate parameters, invalid encoding, unknown hosts and inactive teams. |
| Pairing in `LinkPairing.swift`, `IdentityPairing.kt` and `IdentityProof.kt` | Put invite normalization, challenge fields, deadline, pending approval and refusal transitions beside the link protocol. Return effects to ask the native signer or update the pin. | 4–7 days, high. A device change must invalidate outstanding work. | Exercise a valid invite, wrong team, approval after timeout, pin mismatch, cancellation, key loss and a fresh attempt after disconnect. Reject a response from an older session. |
| Approval domains and field ordering in `ApprovalPayload.swift` and `IdentityApproval.kt` | Replace ordered string arrays at the call sites with typed local, peer and Chief records. Reuse the existing canonicalizer. Validate the selected operation against the current prompt before producing a message. | 2–4 days, high. Some peer approvals are valid only once. | The host verifier accepts all positive vectors. A stale nonce, a changed option, an unsupported peer decision or a missing key sends no approval. |
| Daemon requests and replies in `DaemonClient.swift`, `LiveDaemon.kt` and `AcpmuxRecords.swift` | Share bounded frame decoding, request correlation, capability checks and a typed error category. Keep one native reader per channel. | 4–7 days, medium. Older hosts can omit optional fields. | Match split and coalesced frames, unknown optional fields, a late reply after cancellation, malformed bytes and a response from the wrong generation. |

### State, synchronization and replay

| Work and existing seam | Proposed change | Cost and risk | Acceptance criterion |
| --- | --- | --- | --- |
| Workspace pages and deltas in `WorkspaceSync+CatchUp.swift`, `WorkspaceProjection.swift`, `ArrangementReads.swift` and `LiveTree.kt` | Bind the common page accumulator and cursor transitions. Reuse `SidebarDocFollower` and `PersonalRowsFollower` for their respective deltas and `WorkspacesListStore` for list decisions. Keep these separate from collecting the source tree. | 6–10 days, high. A cursor belongs to one complete snapshot and one channel. | Compare ordered object IDs after expiry halfway through paging, a revision gap, repeated events, reorder, reconnect, daemon restart and switching Macs. Never publish half a snapshot. |
| Cached launch and background catch-up in [cmux-mobile-core](../../cmux-tui/crates/cmux-mobile-core/src) | Expose `read_store` and `catch_up` through a small record API after checking their wire model against the live daemon. Reuse `OwnershipMirror` for its supported object streams. Native code stores versioned data per account. | 5–9 days, high. An incompatible cache requires a clean resync. | Compare a cold launch, cached offline launch, empty delta, stale cursor, interrupted write and logout during refresh. No row from the old account survives the switch. |
| Agent history and Chief in `AcpmuxHub.swift`, `AcpmuxReplay.swift`, `ChiefSession.swift`, `AgentTranscript.kt` and `ChiefSession.kt` | Share history merge, tool and question transitions, error classification and replay around the existing Rust ordering and outbox. Keep the idempotency key stable across reconnect. | 6–10 days, high. The server can acknowledge a send before a history page arrives. | The same trace gives the same ordered rows and pending IDs after pagination, interruption, duplicate events, retry and late acknowledgment. Verify a refusal cannot be promoted to delivery. |
| Feed and notifications in `FeedStore.swift`, `FeedReadMarks.swift`, `PushActions.swift`, `FeedProjection.kt` and `FeedNotificationPolicy.kt` | Use the existing feed push operations on both platforms. Move stable identity, unread watermarks, mute, redaction and action eligibility into shared decisions. Keep registration and delivery native. | 4–7 days, medium. Background execution and lock-screen privacy differ by OS. | Replay old, duplicate, muted, locked, signed-out and wrong-account events. Exactly one allowed reply leaves the outbox. No private preview appears when hidden. |

### Terminal, streaming and files

| Work and existing seam | Proposed change | Cost and risk | Acceptance criterion |
| --- | --- | --- | --- |
| Terminal events in `DaemonTerminalEvents.swift`, `DaemonTerminalSession.swift`, `AgentCLIHybridFrame.swift`, `TerminalProtocol.kt` and `TerminalSession.kt` | Share attach identity, replay boundaries, pending-sequence checks and recoverable overflow. Return bytes, a frame, a resync request or an end event. Kotlin currently requests resync for optional `agent-cli-frame` and `agent-cli-lean` events. | 7–12 days, high. Byte order and bounded buffering are critical. | Compare output and offsets across chunk boundaries, a replay plus pending tail, stale surface reuse, missing hybrid base, slow rendering and reconnect. Never resubmit unacknowledged input automatically. |
| Size ownership and prediction in `TerminalSizeClaim.swift`, `TerminalSurfacePrediction.swift` and Android terminal adapters | Reuse the Rust sizing and prediction APIs. Share the transition that issues a claim, an activity note or a release. Native code supplies measured cells, timestamps, focus and keyboard visibility. | 3–6 days, medium. A keyboard transition can issue an unintended resize. | Match [sizing](../../schemas/terminal-sizing/fixtures.json) and [claim](../../schemas/terminal-size-claim/table.json) vectors. Test two participants, rapid rotation, keyboard dismissal, alternate screen and password echo suppression. |
| Browser and remote display in `BrowserStreamLink.swift`, `ScreenSharingVNCRules.swift`, `StreamWire.kt`, `StreamInput.kt` and `StreamSurface.kt` | Reuse the Rust stream, screen and VNC rules. Centralize input serialization, display coordinates, capability checks and view-only restrictions. Keep video decoding, pointer collection and the local web view native. | 5–9 days, high. The live viewer also needs service support for enrollment. | Compare letterboxing, zoom, trackpad cancellation, keyboard chords, IME, display switch, loss of control and stream closure. Verify a registered live viewer independently of the demo. |
| Attachments in `AttachmentUploads.swift`, `LinkUpload.swift`, `FeedArtifactTransfer.kt` and `FeedArtifactUploads.kt` | Share chunk limits, acknowledgment offsets, resume eligibility and cancellation. Supply file slices through the owning app. | 3–5 days, medium. Android content URIs and iOS file grants can expire. | Cover an empty file, exact chunk boundary, large upload, permission loss, interrupted transfer and duplicate final acknowledgment. Compare byte counts and final digests. |

## Where the platform boundary belongs

- Keep scene and activity lifetimes, navigation, layout, animations, accessibility,
  keyboard composition and text measurement in the native shell. Share a gesture's
  decision rule when it affects a remote operation. Use the Rust trackpad state machine
  as the example.
- Keep secure storage, signing, OAuth presentation and permission prompts native.
  Pass the public challenge and permitted operation to a signer. Never send private key
  material across the binding. The installation token state machine needs a supported
  Android profile before adoption. Its profile test says nothing about user sign-in.
- Keep terminal presentation separate from transport and sizing. iOS uses its native
  Ghostty integration. The Android build packages `web/public/ghostty-vt.wasm`. Replay
  the [terminal corpus](../../schemas/terminal-corpus), including wide and combining
  characters, hyperlinks, scrollback, graphics and alternate screen, and compare cursor,
  selection and visible cells. A common renderer family alone cannot establish parity.
- Keep camera, microphone, media playback, file selection, push registration, background
  scheduling and video surfaces native. `CmuxMobileRealtime` handles voice. Workspace
  synchronization belongs with the live session and object state.
- Keep high-rate data in byte buffers or typed records. Use a JSON operation interface
  only where a low-rate existing contract already takes JSON. Measure allocation,
  throughput and input latency on both devices before changing a hot path.

## How to remove a duplicate implementation

Start with an anonymized trace, a synthetic clock and the expected decisions. Run it against
the current native implementation and the Rust module. Resolve any differences in the
wire contract before switching the caller. Generate both language bindings from the same
revision. Replay the trace through both packaged apps, including cancellation and restart.
Remove the duplicate production rule once the results match. Keep a host-only fallback
explicit and exercise the real binding separately. Link the behavior test and paired captures
from the matrix before calling that row verified.
