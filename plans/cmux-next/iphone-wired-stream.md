# iPhone over the cable: live screen and input through Xcode's CoreDevice

Status: prototype (`Native/IPhoneCoreDevice/`), measured on 2026-12-19. Owner decision: iPhone Use offers two
input and screen options, **Cable** (this document) and **Bluetooth** (`plans/cmux-next/iphone-use.md`), Bluetooth
being the fallback.

## The short answer

Xcode's private CoreDevice frameworks contain both halves (a video stream of the phone's display and touch, button
and key injection), and a third-party process can call them through a small runtime-loaded shim with no entitlement
for everything up to the last step. The probe on this branch proves the plumbing, but neither half produced a
visible result for an unentitled process on this Mac:

- **Video: blocked by an entitlement.** The whole CoreDevice side works (negotiation, `startMediaStream` on the
  phone, the phone starts sending), but the receive side runs in `avconferenced`, which refuses the session:
  `vcMediaStreamSetSessionConfig failed authorization check ... entitlementStatus=2`. The entitlement it wants is
  `com.apple.videoconference.allow-conferencing` (devicectl carries it); it is AMFI-restricted, so an ad-hoc or
  Developer ID binary that claims it is killed at launch (exit 137). Camera and audio-input entitlements do not
  satisfy it. After 30 s the phone gives up with `AVC video stream RTCP timeout` (CoreDeviceError 9015).
- **Input: works.** Tap, Home, drag (Home Screen paging) and keyboard typing all land through the plain
  capability path (`IndigoHIDDigitizer`, `UniversalHIDButton`, `HIDKeyboard`), over the network, no cable, no
  entitlement (round 2 results below). The round 1 "no effect" had two causes: a system local-network permission
  alert covering the screen (it swallows input), and the swipe starting on the AssistiveTouch floating button, which
  the drag moved instead of paging. A swipe up from the bottom edge with `edge: .none` does not trigger the Home
  gesture; it needs `edge: .bottom` (the shim hardcodes `.none` today) or the Home button.

So the core question is answered for input (shippable through the plain capability path) and not for video: live
video for a non-Apple process needs a different receive path (below). Bitrig (v0.36.0, no private entitlements) evidently
gets past both, through the low-level path described under (a) and the UniversalHID service under (b).

### Results (16 Plus, iOS 27.2, over the network: `transportType: localNetwork`, no cable plugged in)

| Step | Result |
| --- | --- |
| Load CoreDevice + shim (dlopen, ABI check) | ok, 5-135 ms; CoreDevice 699.4, shim ABI 1 |
| `iu_cd_list` (`DeviceManager.awaitFullInitialization`, 6 devices) | ok, 220-270 ms |
| `iu_cd_open` (find + `connect()`, tunnel up) | ok, 160-310 ms |
| `makeVideoStream(.receiveMirroredPrimary)` + `activate()` | negotiation ok, phone `startMediaStream` ok (1296x2800, HEVC, TCP over the tunnel); `avconferenced` refuses receive (entitlement); no first frame; 30 s RTCP timeout |
| Digitizer (`IndigoHIDDigitizer`) touch start / move / end | all ok; first send 220 ms (includes `getImplementation`), moves 21-77 ms; round 1 no visible effect (alert up), round 2 lands |
| Button (`UniversalHIDButton`) Home down / up (0x0C/0x40) | ok, down 170-330 ms (includes `getImplementation`), up ~30 ms; round 1 no visible effect (alert up), round 2 lands |
| `devicectl device capture screenshot` (public fallback) | 1.0 s per 1290x2796 PNG |
| `devicectl device capture screenrecording --duration 9` | h264 1290x2796, 430 frames in 9.46 s (~45 fps), starts ~1.2 s after launch, file only |

### Input round 2 (16 Plus, network, alert answered by the person, 2026-12-19)

Each action is one probe run (`demo UDID DIR action ...`, open 147-172 ms first); a `devicectl` screenshot before and
after. Times are the shim call's own duration (the call returns once CoreDeviceService has sent it); the first send
of each kind includes `getImplementation`.

| Action | Result | Send times | Screenshots (`/tmp/iu-coredevice/`) |
| --- | --- | --- | --- |
| Home (consumer 0x0C/0x40) from a foreground app | pass: Home Screen shown | down 246 ms, up 29 ms | `r3-0-before-home.png` -> `r3-1-after-home.png` |
| Tap (0.502, 0.827), Home Screen Search pill | pass: Search opens, keyboard up | down 178 ms, up 39 ms | `r3-5-before-tap.png` -> `r3-6-after-tap.png` |
| Tap Notes back arrow, then compose | pass: note list, then a new empty note | 4/4 calls ok | `r3-7-notes.png` -> `r3-8-list.png` -> `r3-9-before-type.png` |
| Keys `h` (0x0B), `i` (0x0C) | pass: "hi" in the new note | down 154-203 ms, up 69-71 ms | `r3-9-before-type.png` -> `r3-10-after-type.png` |
| Drag 0.15->0.85 (8 moves, 160 ms, also 40 ms and 1200 ms) | pass: Home Screen pages | down 117-229 ms, moves 21-45 ms, up 36-63 ms | `r3-12-swipe1200.png`, `r3-12-swipe40.png` |
| Drag 0.85->0.15 | pass once the start point is clear of AssistiveTouch | down 259 ms, up 63 ms | `r3-15-before-swipe.png` -> `r3-16-after-swipe.png` |
| Drag 0.85->0.15 starting on the AssistiveTouch button | moves the button, no paging | | `r3-2-before-swipe.png` -> `r3-3-after-swipe.png` |
| Swipe up from (0.5, 0.992), `edge: .none` | fail: no Home gesture | down 195 ms, up 62 ms | `r3-10-after-type.png` -> `r3-11-after-swipeup.png` |

Tap-to-visible was not measured precisely (the screenshot path takes about 1 s); every change was visible in the
first screenshot after the call. The UniversalHID service path was not needed. Follow-ups for the shim: pass
`edge` through `iu_cd_touch`, and keep one open session per phone so the 120-260 ms first-send cost is paid once.
Note: the "hi" note stays in Notes (nothing was deleted).

Network: every row above ran with the phone reachable only over the local network (paired, no cable), so the tunnel,
HID calls and stream negotiation all work wirelessly. A cable run was not made (nothing was plugged or unplugged).

Frames saved: `/tmp/iu-coredevice/shot-*.png` (devicectl screenshots before/after each input),
`/tmp/iu-coredevice/rec1.mp4` + `rec1-contact.png` (Home pressed ~3.6 s into the recording: no change).

### What it takes to get video without Apple's entitlement

`avconferenced` authorizes the client that configures the receive stream. Options, best first:

1. **Receive the RTP ourselves** (what Bitrig's shipped `HEVCVideoDecoder` suggests): keep CoreDevice for the parts
   that worked here (`AVCMediaStreamNegotiator` offer/answer ran in-process without an entitlement,
   `RemoteDevice.startMediaStream` with our own receiver socket on the tunnel address), then read the RTP stream on
   that socket, depacketize HEVC (RFC 7798), and decode with VideoToolbox. The open question is media encryption:
   the negotiated `streamConfig` carries SRTP keys in the answer, which the negotiator exposes to the client.
   This is the next experiment; it needs no entitlement by construction.
2. **devicectl as the receiver**: `devicectl device capture screenrecording` already streams at ~45 fps through
   the same machinery under Apple's entitlement, but only to a finished file; not usable live.
3. **Screenshots**: `devicectl device capture screenshot` (1 s) is the floor for agents' screenshots today.

## Route experiments for a live video (branch `iu-cable-video`, 2026-12-19)

Run on the foldable (`00008160-001074203A080036`, iPhone 19,4, iOS 27.2.1) over its wired tunnel, Mac on Xcode 27.3 /
CoreDevice 699.4 / macOS 27.0. The shim gained a Route 1 receiver (`iu_cd_raw_stream`); the probe grew a `raw` command.

### The encryption question is answered: the stream is plaintext

Driving the high-level path once with full os_log tracing of our own process, the config CoreDevice generates for the
receive stream (`-[AVCMediaStreamNegotiator generateMediaStreamConfigurationWithError:]`, in-process, no entitlement)
reads:

```
vcMediaStreamSRTPCipherSuite = 0      vcMediaStreamSRTCPCipherSuite = 0
vcMediaStreamSRTPReceiveMediaKey = {length = 0}   vcMediaStreamIsVideoProtected = 0
vcMediaStreamProtectedContentDecryptionContext = <null>   vcMediaStreamOutOfProcessCodecsEnabled = 0
vcMediaStreamTransportProtocolType = 2 (TCP)   vcMediaStreamRXCodecType = 102 (HEVC)   vcMediaStreamRxPayloadType = 100
```

So CoreDevice screen sharing over the trusted device tunnel carries **plaintext HEVC RTP over TCP, no SRTP, no DRM**.
The doc's "open question is media encryption" is resolved: there is none to defeat. The `StartResponse.connection.
streamConfig.SRTPCipherSuite` the shim reads back confirms it (0). That is what makes Route 1 tractable with no key
handling: receive the RTP, depacketize HEVC, decode.

The AVConference blocker is unchanged and reproduces on the foldable: with the high-level `makeVideoStream` path,
`avconferenced` refuses our unentitled process (`AVConferenceXPCServer ... vcMediaStreamSetSessionConfig failed
authorization check`) at stream setup, and 30 s later the phone gives up (`CoreDeviceError 9015`, AVC RTCP timeout).
The authorization is on the XPC hand-off to `avconferenced`; it does not apply to the negotiation or the socket, both
of which run in our process.

### Route 1 — our own receiver (chosen path)

`iu_cd_raw_stream` does what CoreDevice does up to the hand-off, then keeps the bytes instead of giving them to
`avconferenced`:

1. `AVCMediaStreamNegotiator initWithMode: 5 (mirrored screen) options:{TCP, LAN}` in-process (bridged through the
   Objective-C runtime, `Shim/AVCBridge.m`), `createOffer` -> offer blob. Confirmed to run without any entitlement
   (CoreDevice's own code does the same call in our address space).
2. Open our own `AF_INET6` TCP socket, bind it to our end of the tunnel (`fdc7:…::2`, the local `utunN` address that
   shares the phone's `/64`), learn the port.
3. `RemoteDevice.startMediaStream(with: StartRequest(type: .video, direction: .output, negotiatorOffer:,
   clientSupportedFeatures: 140, receiverIP: ours, receiverPort: ours, options:))` — the phone starts its encoder and
   replies with its sender endpoint and the stream config (SRTP 0).
4. Connect our socket to the phone's sender, read the RTP (RFC 4571 2-byte length framing over TCP), depacketize HEVC
   (RFC 7798 single/AP/FU), assemble access units on the RTP marker, build an `HVCC` format description from the
   in-band VPS/SPS/PPS, and decode with a `VTDecompressionSession` to BGRA, saving PNGs.

**Measured (foldable, 2026-12-19, shim ABI 2, binary built on the fleet lease aws-m4pro-2, run locally):**

Everything up to the bytes works from our unentitled process, and the two things the doc flagged as open are now
settled:

| Step | Result |
| --- | --- |
| `AVCMediaStreamNegotiator` offer in-process | ok, 489-490 byte offer, no entitlement |
| `startMediaStream(receiverIP: ours, receiverPort: ours)` | ok ~180 ms; phone replies with its sender endpoint and `SRTPCipherSuite 0`, `TransportProtocolType 2`, `RxPayloadType 100` |
| TCP to the phone's sender (our own socket, retried) | **connects**, `mode: weDialPhone`, 300-310 ms after start |
| Read RTP off that socket | **0 bytes**: the phone connects but sends nothing |

So the two doubts are cleared in our favour — the media is plaintext (no key work) and the phone accepts our own
socket — but a new wall appears: **the phone does not push RTP until an AVConference RTP/RTCP session handshake
completes, and that handshake is exactly what `avconferenced` gatekeeps.** Driving the phone to *start* sending, not
receiving or decrypting the bytes, is the real barrier. Two confirmations:

- Direct receiver: TCP connects, then silence; the high-level path with the same offer runs AVConference's
  `AVCVideoStream.start`, which sends the phone RTCP and *does* make it stream (that run dies only 30 s later on
  `AVC video stream RTCP timeout`, i.e. the phone was waiting for RTCP from a receiver avconferenced never authorized).
- Piggyback (let CoreDevice's high-level path set up the socket, then read it in-process): across a full 32 s stream
  attempt, scanning our open sockets every 20 ms, **no media socket to the phone ever appears** — only the two Mercury
  control-tunnel sockets (port 63450). When `avconferenced` refuses the session config, CoreDevice never brings the
  media socket up (or tears it down faster than 20 ms) and no video byte reaches our process.

The HEVC depacketizer + `VTDecompressionSession` decode path is built and wired (`HEVCDepacketizer`, RFC 7798
single/AP/FU, in-band VPS/SPS/PPS -> `CMVideoFormatDescriptionCreateFromHEVCParameterSets`, synchronous decode with a
per-frame change metric and decode-latency timing) but has no bytes to decode, so it is unexercised; no frames were
produced. Raw dump `/tmp/iu-cable-video/raw-run/raw-rtp.bin` is 0 bytes.

**The standards-only RTCP kick was tried and the phone rejects it.** After `startMediaStream` the shim now sends the
phone an RFC 4571-framed RTCP Receiver Report (RFC 3550) built from the negotiated `LocalSSRC`/`RemoteSSRC` that the
config exposes. Result: the TCP connect to the phone succeeds (311 ms), but the `send` of our RTCP returns -1 — the
phone has already reset the connection. It accepts the socket and then drops it the moment a receiver that did not come
through AVConference's session setup tries to talk. So the phone gates the stream at the control plane: it will not
send RTP, and resets the connection, unless the receiver completed AVConference's own session handshake (which is the
XPC call `avconferenced` refuses our process). Plain RTP/RTCP is not enough to satisfy it.

**Conclusion for Route 1:** the data plane is fully open to an unentitled process — in-process negotiation, a start
request pointing the phone at our own socket, a successful TCP connection, and plaintext HEVC with no key work — but
the control plane is closed: the phone demands AVConference's session establishment, and that is exactly what the
`com.apple.videoconference.allow-conferencing` entitlement guards. Receiving and decoding were never the barrier;
getting the phone to start is. A live wired screen therefore needs a helper that holds that entitlement (a signed,
Apple-provisioned build — the same mechanism devicectl uses), or a different transport entirely. The HEVC +
VideoToolbox receive/decode code on this branch is ready to consume the bytes the instant something makes the phone
send them.

### Route 2 — devicectl screen recording, read while writing

`devicectl device capture screenrecording` records at up to 60 fps (measured: h264, 1398x2034, 366 frames in 6.255 s
= 58.5 fps; a 3 s run gave 171 frames). But it is **not live**: the recording is written on the phone and arrives on
the Mac only at stop, as a single `Mercury.XPCFileTransfer` (`StopScreenRecordingActionDeclaration.Output(fileTransfer:
..., codec: h264, duration: ...)`). Watching the destination `.mp4` while a 6 s capture ran, its size stayed 0 for ~16
polls (the whole recording) and then jumped to the full 1.5 MB at stop; `lsof` on the devicectl process showed no
growing local media file, only the log. There is no fragmented-MP4 or growing-file or stdout mode to tap. End-to-end
latency therefore is at best `record duration + ~1.2 s startup + transfer`, i.e. seconds, and nothing is available
mid-recording. Clear blocker: store-and-forward by design. Sample: `/tmp/iu-cable-video/frames-r2/devicectl-sample.png`.

### Route 3 — other entitlement-free paths

Within CoreDevice/Xcode, the only live screen machinery is the media-stream server exercised by Route 1; the public
alternatives are `devicectl device capture screenshot` (~1 s per PNG, today's floor) and the Route 2 recorder. No
other public, entitlement-free live frame source turned up. QuickTime's movie-capture path (the old `coremediaio` DAL
"iOS screen capture" device) needs the phone trusted to QuickTime and is a separate, heavier mechanism; not pursued
here because Route 1 reuses the CoreDevice tunnel and session the input path already owns.

## How CoreDevice is put together (what the probe calls)

All on this Mac: Xcode 27.3 (27C47), CoreDevice 699.4, macOS 27.0, iPhone 16 Plus on iOS 27.2.

- `/Library/Developer/PrivateFrameworks/CoreDevice.framework` (arm64e, Swift, built with library evolution) is the
  client. `CoreDeviceUtilities.framework` holds most value types (many keep their old `CoreDevice` /
  `CoreDeviceProtocols` module names through `@_originallyDefinedIn`; the mangled names say `CoreDevice`).
  `CoreDevice.framework/Versions/A/Frameworks/CoreDeviceMediaStreamSupport.framework` is the media client,
  `.../Frameworks/UniversalHID.framework` the HID report types, `Mercury.framework` the XPC layer.
- The privileged side is `CoreDeviceService.xpc` (inside CoreDevice.framework): it holds
  `com.apple.private.CoreDevice.hid`, `...canViewDeviceDisplay`, `...remoted.coredevice` and owns the tunnel to the
  phone. Clients talk to it with Mercury XPC messages whose payloads are Swift `Codable` values (an
  `actionIdentifier` plus an encoded input). A client needs no entitlement: devicectl carries only
  `com.apple.private.CoreDevice.takeDeviceSysdiagnose`, `com.apple.private.sysdiagnose` and
  `com.apple.videoconference.allow-conferencing`; Bitrig carries no private entitlement at all (it is a
  non-sandboxed Developer ID app with camera, audio-input, network-client). The exception is video receive:
  `avconferenced` checks the client for `allow-conferencing` (see the results).
- Speaking the service's XPC protocol directly (without the Swift client) is possible but is not easier or more
  stable: the payloads are Swift `Codable` encodings of the same types, versioned by
  `CoreDeviceDDIProtocolVersion`, so a hand-rolled client breaks exactly when the Swift types change and silently
  instead of with a missing symbol. The Swift client through a shim is the better contract.
- The phone side: the DDI's services, version-checked against the host (`devicectl device info ddiServices`:
  `enforcingCoreDeviceVersionChecks: true`, DDI project `CoreDevice 699.4`). An Xcode whose CoreDevice does not
  match the mounted DDI mounts its own DDI first (Xcode does this on first connect).

### (a) Video: start a stream, get frames

High-level path (what the probe uses; `CoreDeviceMediaStreamSupport`):

1. `DeviceManager.shared` -> `await awaitFullInitialization()` -> `devices: [UUID: RemoteDevice]`, match
   `deviceInfo.udid`; `try await device.connect()` (brings up the tunnel).
2. `let session = MediaStreamSession(clientSessionID: UUID())` (an actor).
3. `let stream = try await session.makeVideoStream(withConfiguration: .receiveMirroredPrimary(layer: CALayer,
   timeout: UInt), fromRemoteDevice: device)` -> `any VideoStream` (an actor; `Event == VideoStreamEvent`).
   Other configurations: `receiveMirroredDisplayByIdentifier(_:layer:timeout:)`,
   `receiveVirtualSecondary(layer:resolution:timeout:)`, `receiveVirtualExternal(...)`, `send(resolution:timeout:)`.
4. `let events = try await stream.activate()` -> `AsyncThrowingStream<VideoStreamEvent, Error>`:
   `.receivedFirstFrame`, `.remoteVideoAttributesChanged(VideoStreamAttributes)` (ratio, contentsRect,
   orientation, scaleFactor), `.receivedLastDecodedFrame(Data)`.
5. Frames render into the `CALayer` passed in step 3 (AVConference's remote video, decoded in `avconferenced`;
   this is the step `avconferenced` refuses without `com.apple.videoconference.allow-conferencing`).
   `await stream.requestLastDecodedFrame()` answers with `.receivedLastDecodedFrame(Data)` (an encoded still).
6. `await stream.invalidate()` stops it.

Underneath (what Bitrig does by hand, `PrivateFrameworksBridge/AVCVideoStream.swift` in its binary):
`AVCMediaStreamNegotiator initWithMode:options:error:` -> `createOffer`; a UDP socket on the tunnel address
(`NetworkUtils.tunnelIPAddress(from:toEndpoint:.host)`, `NetworkUtils.getSocket(address:port:)`);
`RemoteDevice.startMediaStream(with: DeviceMediaStream.StartRequest(timeout:type:.video, direction:.output,
negotiatorOffer:, clientSupportedFeatures:, receiverIP:, receiverPort:, options: [kVideoStreamDisplayMode...,
kAVCMediaStreamOptionClientSessionID...], sessionEventChannel: XPCSideChannel))` -> `StartResponse(negotiatorAnswer,
connection: ConnectionInfo(streamConfig, sender, receiver))`; `setAnswer:withError:`,
`generateMediaStreamConfigurationWithError:`, `generateMediaStreamInitOptionsWithError:`; then AVConference's ObjC
`AVCVideoStream initWithNetworkSockets:options:error:`, `configure:error:`, `setDelegate:`, `start`. The phone sends
RTP (HEVC or H.264) over the tunnel; AVConference decodes. `RemoteDevice.stopMediaStream(with:
StopRequest(stopAll:identifiers:))` ends it. Bitrig also carries its own `HEVCVideoDecoder` (VideoToolbox) and
WebRTC; whether it receives the phone with AVConference or with its own decoder was not determined from the binary
(its AVConference calls would hit the same authorization check seen here, which suggests its own decoder).

### (b) Input: touches, buttons, keys

Two layers, both in CoreDevice:

- **Capability implementations** (what the probe uses): `try await device.getImplementation(for:
  CapabilityStaticMember<HIDDeviceCapability>.digitizer)` -> `any HIDDigitizer` (class `IndigoHIDDigitizer`,
  feature `com.apple.coredevice.feature.remote.hid.digitizer`); `.button` -> `any HIDButton`; `.keyboard` ->
  `any HIDKeyboard`; `.pointer` -> `any HIDPointer`; also `.scroll`, `.vendorDefined`.
  - Touch: `digitizer.send(pointOne: DigitizerPoint(x:y:), pointTwo: DigitizerPoint?, eventType:
    .start|.position|.end, edge: .none, target: .mainScreen)` then `sendBarrier()`. `pointTwo` makes a two-finger
    gesture; `edge` starts edge swipes.
  - Buttons: `button.sendCustomButton(usagePage:usageCode:state: .down|.up)` (consumer page 0x0C: 0x40 home,
    0x30 lock, 0xE9/0xEA volume) or `sendButton(page:code:state:)` with `HIDUsageCode.home/.sleepWake/
    .volumeIncrement/.volumeDecrement/.siri`.
  - Keys: `keyboard.send(key: HIDKeyboardUsageCode(rawValue:), state:)` (page 0x07 usages).
- **UniversalHID service** (what Bitrig's `SendPointer.swift` uses): `getImplementation(for: .universalHidService)`
  -> `any UniversalHIDService`: `createService(properties:)` / `addService(HIDServiceDescriptor)` (e.g.
  `HIDServiceDescriptor.mainPointer()` with `suppressMousePointer`, `routeEventsIgnoringSystemShellPolicy`), then
  `send(report: HIDReport, to: HIDServiceID)` with `UniversalHID.DigitizerReport` / `AbsolutePointerReport` /
  `KeyboardReport` / `ScrollReport` / `CustomButtonReport`, `resetGestureState(service:)`, `removeService`. On the
  wire this is `DDIUniversalHIDServicePayload.Request.createService/send/resetGestureState/removeService` over a
  RemoteXPC peer to `com.apple.coredevice.feature.remote.universalhidservice`. It is the richer path (real
  multi-touch reports, pointer with no cursor, scroll), and the one to grow into.

### Text

There is no text-insertion call in CoreDevice or UniversalHID (no insertText / typeText symbol). Two ways:

- Key usages per character through `HIDKeyboard` (layout-dependent; the Bluetooth driver's keymap in
  `cmux-phone-core` already maps text to usages and can be shared).
- `devicectl device pasteboard copy` (CoreDeviceService holds `com.apple.private.CoreDevice.canAccessPasteboard`;
  the same capability is a `RemoteDevice` action) followed by Command-V as keyboard usages (0xE3 + 0x19). This
  inserts any Unicode text in one step, but replaces the phone's clipboard: restore it afterwards
  (`pasteboard paste` first) and say so in the tool's description. Not exercised on the phone in this probe.

## Version skew: what Bitrig does, what we do

Bitrig ships `CoreDeviceShim.framework` and `CoreDeviceUtilitiesShim.framework` built against CoreDevice 651.19
(Xcode 26.x) and weak-links CoreDevice, CoreDeviceUtilities, Mercury and UniversalHID. The app loads the shim at
runtime (`bitrig_coredevice_shim_create`, overridable with `BITRIG_COREDEVICE_SHIM_PATH`), talks to it through a
Codable action ABI (`CoreDeviceShimABI`: `SendTouchActionDeclaration`, `SendButtonActionDeclaration`,
`SendKeyActionDeclaration`, `SendPointerActionDeclaration`, `ShimDeviceMediaStream`, ...), checks each private symbol
before use ("Missing private framework symbol:"), checks plugin struct sizes ("action input size changed"), and fails
soft ("Private framework shim is incompatible", "Required private frameworks are incompatible").

Why that works: CoreDevice is built with library evolution, so every call the shim makes goes through an exported
dispatch thunk, metadata accessor or enum-case symbol; layouts are fetched at runtime. A newer CoreDevice keeps
working as long as the symbols it uses still exist with the same signatures. A renamed or re-typed API shows up as a
missing symbol, never as silent corruption. The 651 -> 699 jump (Xcode 26 -> 27) kept every symbol Bitrig's shim
imports that the probe also uses.

This branch goes one step further: the shim is compiled against hand-written `.swiftinterface` stubs
(`Native/IPhoneCoreDevice/Stubs`, about 120 lines declaring only what it calls) and linked with
`-undefined dynamic_lookup`, so:

- it builds on any Mac with a Swift toolchain, with or without CoreDevice installed, and the build Mac's Xcode
  version does not matter (the fleet's 27.2 built a shim that loads against this Mac's 27.3 CoreDevice 699.4);
- the host dlopens CoreDevice, CoreDeviceUtilities and CoreDeviceMediaStreamSupport with `RTLD_GLOBAL`, then the
  shim; a missing symbol fails that dlopen with the symbol's name ("incompatible": offer Bluetooth);
- `Native/IPhoneCoreDevice/check-symbols.sh SHIM` lists every symbol the shim needs that the installed CoreDevice
  lacks, with no code run: a CI job can run it against each Xcode the fleet carries.

Remaining risk: a signature change that keeps the same mangled name (none possible for functions: Swift mangles
argument and result types) or a type that becomes `@frozen` (changes the calling convention; not a thing Apple does
to a shipped resilient type). Behavioral changes (coordinate space, new required setup call) are caught by the
probe's live run, which belongs in the nightly iPhone check.

## Setup detection (what the Cable option checks, in order)

Each check gives one setup step or "unavailable", as `IPhoneDriverReadiness` does:

1. **Xcode installed with its device components**: `/Library/Developer/PrivateFrameworks/CoreDevice.framework`
   exists and its `Resources/Info.plist` `CFBundleVersion` is present (699.4 here). Missing: "Install Xcode and open
   it once" (Xcode's first launch installs CoreDevice; `xcodebuild -runFirstLaunch` does the same, and `devicectl`'s
   wrapper runs it when the version differs from the Xcode's `EXPECTED_VERSION`). `xcrun devicectl --version`
   names the CLI version.
2. **The shim loads**: host dlopen as above. Failing: "This Xcode is newer than cmux's cable driver knows; using
   Bluetooth" (and report the missing symbol to telemetry).
3. **Phone known and paired**: `DeviceManager.devices` (or `devicectl list devices --json-output`):
   `connectionProperties.pairingState == "paired"`, `hardwareProperties.reality == "physical"`. Unpaired: "Connect the
   iPhone with a cable and tap Trust".
4. **Developer Mode on**: `devicectl device info details --json-output`:
   `deviceProperties.developerModeStatus == "enabled"`. Else: "Turn on Developer Mode (Settings > Privacy &
   Security)".
5. **DDI usable**: `devicectl device info ddiServices --json-output`: `ddiMetadata.isUsable == true` and
   `contentIsCompatible == true`; `deviceProperties.ddiServicesAvailable` in details turns true once mounted.
   Not mounted: CoreDevice mounts it on connect (`RemoteDevice.enableDeveloperDiskImageServices(options:)`); failure
   text from CoreDevice goes to the person.
6. **Features present** (details `capabilities[].featureIdentifier`): screen needs
   `com.apple.coredevice.feature.startmediastream`, `...stopmediastream`, `...viewdevicescreen`; touch needs
   `...remote.hid.digitizer` (or `...remote.universalhidservice`); buttons `...remote.hid.button`; keys
   `...remote.hid.keyboard`. A missing one disables just that input, with Bluetooth covering it.
7. **Unlocked**: `devicectl device info lockState`: `passcodeRequired == false`; locked: "Unlock the iPhone".

## Recommended design for cmux-next

- **Helper process, not the app**: a small `cmux-iphone-cable` helper (the probe's host, grown) loads CoreDevice and
  the shim. CoreDevice starts a tunnel, an XPC service connection and AVConference in-process; keeping that out of
  the app means a CoreDevice crash or hang (or a future Xcode beta) never takes cmux down, and the app's Hardened
  Runtime library validation is unaffected (the helper needs `com.apple.security.cs.disable-library-validation`
  only if it is signed with library validation on, since CoreDevice is Apple-signed but the shim is ours: sign both
  with the cmux team ID and no exception is needed). Same placement rule as Computer Use: the helper that holds the
  grants does the work.
- **Shim = the only Swift that touches CoreDevice**: `libIPhoneCoreDeviceShim.dylib` with a C ABI of
  `iu_cd_*` functions taking and returning JSON (this branch: list, open, stream start/frame/stop, touch, button, key,
  free, abi version). It is built separately (any Swift toolchain, stubs only), shipped inside the app bundle, loaded
  by the helper after CoreDevice. Version-checked: `iu_cd_abi_version` against the helper, CoreDevice's
  `CFBundleVersion` recorded, symbol completeness by dlopen.
- **Rust owns the logic**: device selection, readiness (the checks above, as a Rust function over the JSON of
  `devicectl`/shim results), gesture planning (tap, long press, swipe as timed touch sequences; text to key usages,
  shared with the Bluetooth keymap in `cmux-phone-core`), coordinate mapping (points to the digitizer's unit square
  using the stream's `VideoStreamAttributes.contentsRect`/ratio), and the choice Cable vs Bluetooth. The helper is a
  thin loop: JSON lines in (from the app/daemon), shim calls out.
- **Screen**: blocked until the receive path above is solved. If AVConference receive is ever usable, the stream
  renders into a `CALayer`; for the phone pane, host that layer's content in the app. Across
  a process boundary that means the helper creates the layer in a `CAContext` and the app shows it with a
  `CALayerHost` (contextId), which is zero-copy and keeps the full frame rate; or the helper reads frames as
  IOSurfaces and passes them over XPC. With our own RTP receiver (option 1), the helper decodes to IOSurface-backed
  pixel buffers and the app shows them the same way. Until then, screenshots come from `devicectl device capture
  screenshot` (1 s).
- **Driver**: a new `IPhoneDriverKind.cable` implementing `IPhoneDeviceDriver` (screenshot, screenPoints, send) on
  top of the helper; registered in `IPhoneDriverWiring` before Bluetooth; readiness from the checks above. Bluetooth
  stays registered as the fallback when Cable is not ready or an input is missing.
- **Tests**: the stub interfaces plus `check-symbols.sh` in CI against each fleet Xcode; the probe's `demo` as the
  nightly real-phone check (frames + a reversible swipe), holding the phone lock.

## Reproduce

```bash
# build (any Mac with a Swift toolchain; agents: through the fleet)
Native/IPhoneCoreDevice/build.sh /tmp/iu-coredevice/bin
Native/IPhoneCoreDevice/check-symbols.sh /tmp/iu-coredevice/bin/libIPhoneCoreDeviceShim.dylib   # empty = loads
mkdir /tmp/iphone-use-UDID.lock
/tmp/iu-coredevice/bin/iu-coredevice-probe list
/tmp/iu-coredevice/bin/iu-coredevice-probe demo UDID /tmp/iu-coredevice/run1 frames 10 action home
rmdir /tmp/iphone-use-UDID.lock
```
