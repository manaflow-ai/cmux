# Synthetic screen-sharing viewer check

Leo, 2026-11-27: "these feel extremely mockable to be de facto enough".

Detector, two halves sharing one loop (`SyntheticScreenShare`, DEBUG and Demo builds only):

- Decode: `CmuxMobileBrowserStreamTests/SyntheticScreenSharingTests`. Every frame must
  decode in order, at its size, within 2 seconds. `cmux/ios-fast` runs it for viewer,
  transport and dependency paths, including broad changes that otherwise fall back to
  compile-only; the normal kit simulator suite runs it too.
- Presentation: `SyntheticScreenSharingUITests`. It launches the app with
  `CMUX_SCREEN_SHARE_SYNTHETIC=1`; `SyntheticScreenShareProbe` runs the loop with the
  decoder's layer in the app's real window scene and publishes `PASS ...` or `FAIL ...`
  on `debug.screenShareSyntheticSummary`.

Why the split: `displayedPixelBuffer()` needs the layer composited, which needs a window
in a window scene. The SwiftPM kit test host has none (`connectedScenes` is empty), so a
pixel readback there can never pass (cmux#63092 at cebabaaa0936: "window scene: false,
displayed: none").

FlowSuite's `screen-share-synthetic-frames` selects both halves for viewer, transport,
rd host/link/protocol, probe and test changes, plus the kit manifest/resolution and both
Rust workspaces' manifest, lockfile and toolchain changes.

The host fixture encodes 20 changing grey pictures with VideoToolbox, at both
320×240 and 1280×720. Its Annex-B frames enter the production `Sink` used by the
cmux.rd screen viewer, then `BrowserVideoDecoder`, VideoToolbox and
`AVSampleBufferVideoRenderer`. The app half reads `displayedPixelBuffer()` and checks
each frame's dimensions and grey value. A decoded callback or successful enqueue
alone cannot pass it: a frozen, black or stale display fails.

In the app half every frame must arrive, decode and present. Each picture has a
2-second failure bound; delivery-to-displayed-pixels p95 must stay below 250 ms. The
p95 uses the nearest-rank sample (including the first frame); its clock starts when the
encoded frame enters the sink, so it does **not** claim capture/encode/network latency.
The bound catches a visibly stalled viewer and leaves room for simulator scheduling.
`SCREEN_SHARE_SYNTHETIC` lines report dimensions, counts, p95 milliseconds and total
wall seconds (encoding included); the UI test attaches them.

```sh
cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
  --arg test --arg only=CmuxMobileBrowserStreamTests/SyntheticScreenSharingTests \
  --arg ui=SyntheticScreenSharingUITests \
  --artifact artifacts/ios-sim/evidence.zip
```

This uses existing simulator test targets and requires no physical phone. Compile
and simulator setup are separate costs from the measured warm test body; use the
existing kit/FlowSuite run instead of booting a simulator for an hourly probe.

Scope: this detector covers the cmux.rd viewer. The separate WebRTC
`ScreenSessionView`/`ScreenVideoView` path needs its own synthetic check; this
receipt must not be counted as coverage of that path.

Limits: the synthetic source bypasses desktop capture permission and the network.
Pairing, version skew, Braid carriers and roaming have their own protocol tests.
This decoder/display check does not establish real radio behavior, display scanout,
hardware decoder throughput, thermal behavior, or full-screen viewer layout. Keep
occasional real-device/capture sanity checks advisory; none is a prerequisite for
this gate.
