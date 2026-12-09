# Browser permissions through the shared helper

Status: design, 2026-11-30. Owner: browser-permissions lane. Trust-policy change: recommendation posted on
manaflow-ai/cmux#13742 before anything lands. Chromium paths are at tag `157.0.8103.66` (the in-tree fork,
manaflow-ai/cef `cmux/in-tree-pages`, `CHROMIUM_BUILD_COMPATIBILITY.txt`). `shim/` =
`Packages/macOS/CmuxNext/CEFShim/src/`, `B/` = `Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/`.

## 1. The request

Aziz, 2026-11-30:

- "any permission required for the browser, e.g. locations. screen sharing shouldnt require the app to start
  and they should have the same shared permissions as the cmux app. we have a single process which shares
  these permissions across all services in our app right? can we use that here?"
- "the shared helper i was thinking of is the one we use for computer use and screen sharing, cmux Remote"
- On macOS prompts naming the helper instead of "cmux" in dev builds: "thats fine for now".
- "dont take any shortcuts to my request".

So: a page's location, camera, microphone and screen share are charged to the one helper identity that
Computer Use and Screen Sharing already use; a new grant never restarts cmux; a grant made once serves every
build of the channel.

## 2. Which helper (the decision)

The user named cmux Remote. Since #69368 (merged 2026-11-30 06:50Z) cmux Remote no longer runs Computer Use or
Screen Sharing in any default build:

| Build | Embeds cmux Remote | Computer Use and Screen Sharing run in |
| --- | --- | --- |
| DEV (`Debug`), bench | no (`embed-cmux-remote-dev.sh` skips unless `CMUX_NEXT_SKIP_CMUX_REMOTE=0`) | `cmux DEV Helper.app`, `com.cmuxterm.app.debug.screen-sharing` |
| NIGHTLY, RC, Release | no (`CMUX_NEXT_EMBED_CMUX_REMOTE_IN_RELEASE` unset, decision 2026-11-16) | `cmux NIGHTLY Helper.app`, `com.cmuxterm.app.nightly.screen-sharing`, Developer ID 7WLXT3NR37 |
| A build that opts in to cmux Remote | yes | cmux Remote (`com.cmuxterm.remote[.dev]`) |

`<app> Helper.app` is `Contents/Library`'s Rust `cmux-screen-sharing` (cmux-tui/crates/cmux-rd-host), started
with responsibility disclaimed from one verified copy per bundle id
(`~/Library/Application Support/cmux-next/helper/<bundle id>/`), by the app (`MacScreenHelper`,
`SignedHelperLaunch`) and by the daemon (`computer_use_host/macos.rs`, `__computer-use-worker`).
plans/cmux-next/screen-sharing-helper.md.

Options:

- **A. cmux Remote only.** Re-enable it in DEV, re-sign its pin through main's
  `cmux-next-cua-helper-dev-sign.yml` with new entitlements, and decide Release embedding. Every build would
  then hold two capture identities (cmux Remote for pages, `<app> Helper` for Computer Use and Screen
  Sharing): the person grants Screen Recording twice. That contradicts "the same shared permissions across all
  services".
- **B. `<app> Helper` only.** One identity per channel, already shipped in NIGHTLY and Release. A build that
  opts in to cmux Remote would again have two identities.
- **C (chosen). One capture service, hosted by the helper that runs Computer Use in that build:** `<app> Helper`
  by default, cmux Remote when the build embeds it. Pages always share grants with Computer Use and Screen
  Sharing, in every build; the user's literal name holds whenever cmux Remote is the build's shared helper.
  The coordinator confirmed C on 2026-11-30 and told the user, who can override it.

The macOS prompts therefore name "cmux DEV Helper" (DEV), "cmux NIGHTLY Helper" (NIGHTLY), "cmux Helper"
(stable), or "cmux Remote (dev)" in a build that embeds it. The user accepted a helper name in dev prompts
("thats fine for now"); a shipped build's prompt naming "cmux NIGHTLY Helper" is the same identity the person
already granted for Computer Use.

**DEV gap.** A DEV Helper is signed with the build's identity, ad hoc on the fleet (try4 has no TeamIdentifier).
macOS keys an ad hoc grant to the cdhash, so a DEV build whose helper bytes differ asks again. The helper binary
is cached by the source of `cmux-tui/crates` and its Info.plist is the same for every DEV tag, so two tags built
from the same helper source have the same cdhash and share the grant; a helper source change asks once more.
Follow-up F1 (section 11): a pinned, team-signed DEV Helper (the cmux Files (dev) pattern: pin JSON, CI signer on
main, embed phase), size about 2 days plus one CI signing run.

## 3. Today: everything is charged to cmux

In-tree runs Chromium's browser process inside the cmux app: `B/CEF/CEFRuntime.swift:509` ->
`initialize` (:641) -> `shim.initialize` (:737) -> `shim/shim_process.mm:526` `CefInitialize` with
`external_message_pump` on cmux's main thread (cef-helper-app-DESIGN.md section 2, row 1). The separate
Chromium host (`shim/browser_host_main.mm`) runs only behind `browserHost.helperPrototype` (default off).

The popup lane's live read of try4 (pid 17190, 2026-11-30): GPU 18164, network 18168, storage 18199, audio
29598 and video capture 29599 are direct children of cmux, and `responsibility_get_pid_responsible_for_pid`
returns 17190 for every one, the GPU process included.

| Capability | Where Chromium calls macOS today | Charged to |
| --- | --- | --- |
| Screen share | `content/browser/renderer_host/media/in_process_video_capture_device_launcher.cc:176-221` `CreatePlatformDependentVideoCaptureDevice` -> `CreateScreenCaptureKitDeviceMac` (`content/browser/media/capture/screen_capture_kit_device_mac.mm:782`), in the browser process | cmux |
| Location | `chrome/browser/browser_process_platform_part_mac.mm:72-76` installs `SystemGeolocationSourceApple` at startup; its `CLLocationManager` (`services/device/public/cpp/geolocation/system_geolocation_source_apple.mm:46`, `:139`, `:212`) runs in the browser process | cmux |
| Camera | the video capture service (utility process, `media/base/media_switches.cc:1122` `kRunVideoCaptureServiceInBrowserProcess` off) -> `media/capture/video/create_video_capture_device_factory.cc:75-79` `VideoCaptureDeviceFactoryApple` -> `media/capture/video/apple/video_capture_device_avfoundation.mm:442` | cmux (the utility is cmux's child) |
| Microphone | the audio service (utility, `media_switches.cc:156` `kAudioServiceOutOfProcess` on) -> `media/audio/mac/audio_manager_mac.cc:903` `MakeLowLatencyInputStream` -> `AUAudioInputStream` | cmux |

The app's gate (`B/Core/BrowserSystemCaptureGate.swift`) asks for cmux's own Screen Recording, camera and
microphone, and its Screen Recording text tells the person to "reopen cmux": a grant restarts every terminal,
chat and agent pane.

**The GPU process.** `MacDisclaimGpuTccResponsibility` is on by default
(`content/browser/gpu/gpu_process_host.cc:155-158`) but disclaims only when the browser is *not* its own
responsible process (`:477-482`, `!base::IsCurrentProcessSelfResponsible()`, the case of Chrome started from a
terminal that holds grants). cmux opened by LaunchServices is self-responsible, so its GPU process is charged to
cmux by upstream design, and the guard in `shim/command_line_switches.h` only keeps cmux from turning that
defence off. Consequence: today every Chromium helper (GPU, network, audio, video capture, renderers) runs with
whatever camera, microphone and Screen Recording grants cmux holds, and so do shell programs in a Release build's
terminals (the daemon is not disclaimed there). Moving the browser's capture grants off cmux's identity removes
the reason a person would grant cmux these at all. The comment in `command_line_switches.h` is corrected in this
change.

## 4. Security rules

The shared helper holds Accessibility and Screen Recording for Computer Use; capture grants concentrate more power
in it. So:

1. **No Chromium code under the helper.** No Chromium process (browser, GPU, renderer, utility) is a child of the
   helper or runs in it. Chromium stays the app's child, charged to cmux. The helper runs only cmux's capture code
   and hands Chromium *data*: location fixes, camera and screen frames as IOSurfaces, microphone audio in a shared
   ring.
2. **Only the verified app asks.** The capture worker serves exactly one peer: the cmux app that started it, over
   an inherited socket pair (no named socket, nothing another process can connect to). It checks the peer's audit
   token (`LOCAL_PEERTOKEN`) on that socket: a team-signed helper requires the peer to satisfy
   `anchor apple generic and certificate leaf[subject.OU] = <its own team>` with a `com.cmuxterm.app*`
   identifier (the rule `cmux-rd-host/src/webrtc_child.rs` applies to its child); an ad hoc DEV helper accepts
   only its spawning cmux process, by pid and start time from the inherited channel's audit token matched
   against its parent. That token names the last process to use the app's end, not the pair's maker: the worker
   reads it again before each line and ends when another process used that end last, but that catches a leaked
   descriptor only while the app has not used its end since. What keeps other processes off the channel is that the
   app's end is close-on-exec and never handed on, and a `start` still needs the consent key. In a cmux Remote build
   the same channel goes through cmux Remote's app socket,
   which admits only the verified app by audit token plus the per-launch secret (docs/cmux-remote.md, IPC).
3. **A consent token per capture.** Each start carries a token minted by cmux's own prompt answer for that page
   and origin (section 6). The worker refuses a start without a valid, unused, unexpired token of the same kind.
4. **No other starter.** Shells, agents, pages, the daemon and other local processes have no path to the worker:
   it has no socket, no CLI verb, no MCP tool and no daemon method. Computer Use's worker is a different process
   with a different channel; nothing it serves reaches page capture.
5. **Capture ends** when the page's request ends (track stopped, `getDisplayMedia` stream ended), its tab closes
   or navigates away, cmux revokes consent (the indicator's Stop, a site setting set to Block), the app ends (EOF on
   the channel), or the helper exits.
6. **Capture is shown:** macOS's own indicators (the menu bar's purple Screen Recording item, the camera's light,
   the orange microphone dot, the location arrow), which name the helper, and cmux's own indicator on the tab and in
   the omnibar (section 9).

## 5. Processes and channels

```
cmux.app (Chromium's browser process in-tree; Chromium's helpers are its children, charged to cmux)
  │ inherited socketpair (control) + Mach rendezvous (frames)        capture code only, no Chromium
  └─ disclaimed posix_spawn ──► <app> Helper: cmux-screen-sharing __browser-capture   (its own responsible process)
                                   ScreenCaptureKit, AVCaptureSession, AUHAL input, CLLocationManager
```

A new worker mode of the existing helper, `__browser-capture`, not a mode of the Computer Use worker:

- **Same identity.** Same executable and bundle, so the same grants as Computer Use and Screen Sharing.
- **Its own process.** The Computer Use worker serves agents on a socket the daemon hands to acpmux; page capture
  must never share an address space with code agents can reach, and a crash in one must not end the other.
- **Owned by the app.** The app starts it on the first capture and ends it with the app (EOF). A grant needs no
  restart of anything long-lived: the next capture starts a fresh worker. The daemon does not own it: page capture
  only exists while the app runs.
- **cmux Remote build:** the app opens channel `browser-capture` on cmux Remote's app socket
  (`CmuxRemoteService.openChannel`); the host starts `cmux-remote worker browser-capture`, which runs the same Rust
  capture service as a dylib (`libcmux_browser_capture.dylib`, C ABI, as `libcmux_computer_use.dylib`). Slice 5.

Channels:

| What | Transport | Why |
| --- | --- | --- |
| Control: hello, sources list, start, stop, status, events | JSON lines on the inherited `socketpair(AF_UNIX, SOCK_STREAM)` | private by construction; the audit token is read from it |
| Consent key | 32 random bytes in the first control line (`hello`), made per worker | never in argv, env or logs; the socket pair is private |
| Screen and camera frames | Mach messages carrying `IOSurfaceCreateMachPort` send rights (`cmux-rd-host/src/mac/frame_port.rs` has the layout). The app checks in a random 128-bit bootstrap name before it spawns the worker and names it in `hello`; the worker looks it up and sends a hello message first. The app accepts only messages whose audit trailer (`MACH_RCV_TRAILER_AUDIT`) names the worker's pid, pinned to the pid version of that first message. Sends never block (a full queue drops the frame). Receiver contract: queue limit 1, and a use count (`IOSurfaceIncrementUseCount`) on each surface as it arrives; the worker keeps its last 3 sent frames retained, so no reused surface is written while a message naming it is on its way | zero copy (Chromium's own way to give IOSurfaces to children, `base/apple/mach_port_rendezvous_mac.cc:46,156`); Unix sockets cannot carry Mach ports |
| Microphone audio | a shared memory ring (one `shm_open` region, fd passed with `SCM_RIGHTS`): float32 frames, a 64-byte header with atomic write and read positions, 200 ms of audio; a byte on the control socket wakes a blocked reader at most every 10 ms | one copy into Chromium's own ring; no Mach port needed |
| Location fixes | `position` events on the control socket | a few per second at most |

The app-side client lives in the CEF shim (C++), not Swift: frames never cross Swift or the main thread. Swift
spawns the worker (`SignedHelperLaunch`, the same staging and disclaim) and hands the shim the two descriptors.

## 6. Consent tokens

- **Minted** in `cmux_shim_permission_continue` when the result is Allow for a capture kind: the one function
  through which cmux's prompt bar, or cmux's own site store answering for the person, grants a Chromium capture
  request. `token = HMAC-SHA256(key, "cmux-capture-v1\n{kind}\n{source}\n{grant id}\n{browser id}\n{origin}\n{not_after_ms}")`
  (newline-separated; `source` is the display or window the person picked, so a token for one window cannot capture
  the whole screen), `not_after` = now + 60 s (the worker refuses a token that claims more), `grant id` 128 random bits as
  32 lowercase hex digits. Kept in the shim, keyed by browser and kind.
- **Bound to the request.** Display capture: the grant id becomes the device id Chromium opens
  (`cmux-external:<grant id>`, fork change in `libcef/browser/media_access_query.cc:206-218`), so the device
  start names its own grant. Camera and microphone: the fork passes the requesting frame's browser id at device
  start (the audio broker has `render_process_id()`/`render_frame_id()`, `content/browser/media/audio_input_stream_broker.cc:124-131`;
  the video path resolves the session's requester), and the start consumes that browser's unused token of the
  kind. Location: Chromium's system source is process wide, so the worker watches while at least one site holds a
  live location grant. The grant is Chrome's one-time grant for the origin, which serves every tab showing it until
  the last one closes or navigates away, so the token opens the site's session and the shim closes it with that
  last tab (`CEFShim/src/location_sessions.h`); a grant whose site lost its session (refused, no worker, the worker
  ended) is taken back, so the page asks again.
- **Every capture passes cmux's decision.** Chromium would otherwise remember an Allow and start the next capture
  without asking cmux. The fork maps cmux's Allow for camera, microphone and location to Chrome's one-time grant
  (`delegate_->AcceptThisTime`, `libcef/browser/permission_prompt.cc:145-150`, behind switch
  `cmux-capture-grants-once`): cmux's site store is the one memory, and a remembered Allow there answers without
  a bar but still mints a token. Screen sharing is already asked every time.
- **Checked** by the worker: HMAC, kind, `not_after`, grant id unused. A refused start answers `consent_refused` and
  the page's request fails (NotAllowedError for display capture, NotReadableError for devices).

## 7. Each permission

### 7.1 Screen sharing (slice 1: the restart pain)

| | |
| --- | --- |
| Privileged call | worker: `SCShareableContent` (list), `SCStream` with `SCContentFilter` for the display or window, frames as `CVPixelBuffer`/IOSurface (`cmux-rd-host/src/mac/capture.rs`, already in the helper) |
| To Chromium | new fork class `CmuxExternalCaptureDevice : IOSurfaceCaptureDeviceBase` (`content/browser/media/capture/io_surface_capture_device_base_mac.h:37` `OnReceivedIOSurfaceFromStream`, as `screen_capture_kit_device_mac.mm:450-539` does). `CreatePlatformDependentVideoCaptureDevice` (`in_process_video_capture_device_launcher.cc:176`) creates it for a `cmux-external:` id before the ScreenCaptureKit branch at `:196`. The device asks the embedder to start (`cmux_external_capture_start`), the shim sends `start` with the token, and each IOSurface the shim receives goes to `cmux_external_capture_frame(device, IOSurfaceRef, content rect, scale, timestamp)`, which posts it to the device thread |
| Source choice | cmux's own question lists the worker's displays and windows (`sources` answer, names and small thumbnails, read only after the person clicked Share); the person's pick is the grant. Without Screen Recording the bar shows "Allow cmux DEV Helper to record the screen" first. Complement (not a substitute): the worker can show macOS's `SCContentSharingPicker` instead, which needs no Screen Recording grant at all (`media_switches.cc:1541` `kUseSCContentSharingPicker` is Chromium's own flag for it, off; it would run the picker in cmux, so cmux does not turn it on) |
| Latency, CPU | one Mach message per frame (~20 us), no pixel copy: the same IOSurface ScreenCaptureKit wrote is wrapped as a GpuMemoryBuffer, as today. Worker CPU equals today's in-process ScreenCaptureKit cost (frame callbacks only). Start: worker spawn plus staging check, about 60 ms the first time in an app run (warm afterwards); `SCShareableContent` 30-150 ms, as today |
| Failure, fallback | worker cannot start or is refused: the page's request fails with NotAllowedError and the bar says why (named helper, Open System Settings). Screen Recording off: the request waits (the callback is held) while the bar shows the helper's grant notice; when the app becomes active again it probes the helper (`cmux-screen-sharing permissions`) and, granted, starts the capture and resolves the page's promise. Worker dies mid-share: the device reports an error and the track ends; the indicator clears. A build with no helper, or a fork below API 42: today's path (in cmux, `BrowserSystemCaptureGate`, cmux's own grant), unchanged |
| macOS prompt | "“cmux NIGHTLY Helper” would like to record this computer's screen and audio." (macOS's text, the helper's `NSScreenCaptureUsageDescription`). System Settings then offers "Quit & Reopen" for the helper, not cmux |
| cmux's question | "example.com wants to share your screen." with the source list, Share and Don't Allow. The list (`B/UI/ScreenSharePickerView.swift`): the displays (the main one first, selected), a hairline, the windows; 5.5 rows show, then it scrolls with a hairline under it; a double click shares. Before macOS has asked for the helper, the bar asks first: "example.com wants to share your screen. cmux shares it through cmux NIGHTLY Helper, and macOS will ask you to allow it once." with Don't Allow and Continue; Continue shows macOS's prompt for the helper. When the grant is off (macOS asked before, or the person came back with it still off) the bar gives the steps ("Allow cmux NIGHTLY Helper to record the screen: 1. In System Settings › Privacy & Security › Screen & System Audio Recording, turn on cmux NIGHTLY Helper. 2. Come back to cmux and choose what to share.") with Not Now and Open System Settings. Each was picked from two looks (list over a pop-up menu, asking first over Settings first); every state is the UI shell's `screen-share-picker` and `screen-share-grant` scenes |

### 7.2 Location (slice 2)

| | |
| --- | --- |
| Privileged call | worker: `CLLocationManager` on its main run loop: `requestWhenInUseAuthorization` (the first time, on a page's request after cmux's Allow), `startUpdatingLocation` with `desiredAccuracy` from the page's `enableHighAccuracy`, `stopUpdatingLocation`; `authorizationStatus` for status |
| To Chromium | a cmux `SystemGeolocationSource` (`services/device/public/cpp/geolocation/system_geolocation_source.h:28-80`), `CmuxGeolocationSource` in `libcef/browser/`, installed with `GeolocationSystemPermissionManager::SetInstance` (`geolocation_system_permission_manager.cc:45`) in CEF's main parts before `BrowserProcessPlatformPart::PreMainMessageLoopRun` (`browser_process_platform_part_mac.mm:72`), which installs Apple's source only when none is set. `RegisterPermissionUpdateCallback` reports the helper's status; `RequestPermission`, `StartWatchingPosition(high_accuracy)` and `StopWatchingPosition` call the embedder; `cmux_geolocation_position(...)` and `cmux_geolocation_error(...)` notify the `PositionObserver`s. Chromium's `CoreLocationProvider` (`services/device/geolocation/core_location_provider.cc:45-60`) works on it unchanged. No `CLLocationManager` is ever made in cmux |
| Latency, CPU | a fix is one JSON line (~50 us); CoreLocation's own cadence (1-5 s with Wi-Fi). Worker idle otherwise |
| Failure, fallback | denied for the helper: the source reports `kDenied`, the page gets PERMISSION_DENIED, and cmux's bar shows the helper's Location Services notice with Open System Settings. Worker gone: `kNotDetermined` until a new worker answers; positions stop with POSITION_UNAVAILABLE. No helper / old fork: today's path |
| macOS prompt | "“cmux NIGHTLY Helper” would like to use your current location." with the helper's `NSLocationUsageDescription`: "Web pages you allow in cmux can use your location." |
| cmux's question | unchanged: "example.com wants to know your location." |

### 7.3 Camera (slice 3)

| | |
| --- | --- |
| Privileged call | worker: `AVCaptureDevice.DiscoverySession` (list), `AVCaptureSession` with `AVCaptureVideoDataOutput` in a `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` IOSurface-backed format at the page's size and rate; `requestAccessForMediaType:` the first time |
| To Chromium | camera capture moves to the browser process's in-process launcher: `VideoCaptureProviderSwitcher::LaunchDeviceAsync` (`content/browser/renderer_host/media/video_capture_provider_switcher.cc:33`) sends `DEVICE_VIDEO_CAPTURE` for a `cmux-camera:` device id to the in-process launcher, which creates the same `CmuxExternalCaptureDevice`; `GetDeviceInfosAsync` (`:75`) lists the worker's cameras (names as macOS gives them, ids `cmux-camera:<hash of uniqueID>`), and with switch `cmux-external-capture` lists no AVFoundation device, so Chromium's video capture service never opens a camera. Frames: as 7.1 |
| Latency, CPU | as 7.1: one Mach message per frame; AVFoundation's IOSurface reaches the renderer without a copy. Camera start 300-800 ms (the device's own) |
| Failure, fallback | as 7.1, NotReadableError when the worker refuses or the device fails; the bar shows the helper's Camera notice when access is off |
| macOS prompt | "“cmux NIGHTLY Helper” would like to access the camera." with "Web pages you allow in cmux can use your camera." |

### 7.4 Microphone (slice 3)

| | |
| --- | --- |
| Privileged call | worker: an AUHAL input unit (`kAudioUnitSubType_HALOutput`, input enabled) on the chosen device, 48 kHz float32, 10 ms render quantum; `AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio` the first time |
| To Chromium | the audio input broker (`content/browser/media/audio_input_stream_broker.cc:124`) creates, for a `cmux-mic:` device id, a browser-side `CmuxExternalAudioInputStream` that implements `media::mojom::AudioInputStream` and fills Chromium's own `ReadOnlyAudioDataPipe` (shared memory plus sync socket, the same contract the audio service gives the renderer) from the worker's ring on a real-time audio thread. Enumeration: `MediaDevicesManager` audio inputs come from the worker under `cmux-external-capture`. The audio service keeps output and loopback; it never opens an input device |
| Latency, CPU | +10 ms worst case (one quantum of buffering in the ring) over today's input path; one 1.9 KB copy per 10 ms quantum (mono) |
| Failure, fallback | ring underrun: silence frames, counted; worker gone: the stream reports an error and the track ends |
| macOS prompt | "“cmux NIGHTLY Helper” would like to access the microphone." with "Web pages you allow in cmux can use your microphone." |

## 8. Grants without a restart

- macOS asks the helper (its own responsible process) the first time the worker makes the privileged call, never
  at launch (LAUNCH-NO-TCC-PROMPTS holds: no worker starts before a page asks and the person allows).
- After a Screen Recording grant, System Settings offers "Quit & Reopen" for the helper. The capture worker ends
  (a quit, or LaunchServices' reopen finds `cmux_rd_host::is_launch_services_open` and exits); cmux sees EOF, and
  the next start spawns a fresh worker that reads the new grant. cmux itself never restarts.
- In a cmux Remote build, the host already turns Quit & Reopen into a worker restart and cancels the quit
  (`RemoteHost.applicationShouldTerminate`).
- The app probes the helper's grants (`cmux-screen-sharing permissions` today; `camera`, `microphone`,
  `location` added) when it becomes active, the moment the person comes back from System Settings. A held
  request then completes. Nothing polls.

## 9. Indicators

cmux NEXT has no page capture indicator today (no `OnMediaAccessChange` consumer in the shim or the app): this is
new UI, and a new indicator design gets two variants for review before it ships.


- macOS: the purple menu bar item ("cmux NIGHTLY Helper is recording your screen"), the camera light, the orange
  microphone dot and Control Center's "cmux NIGHTLY Helper is using the microphone", the location arrow.
- cmux: a capture badge on the tab (screen, camera, microphone, location glyphs, `CefDisplayHandler::OnMediaAccessChange`
  plus the worker's own `capturing` events, so a badge shows only while the worker really captures) and an omnibar
  chip "Sharing screen · Stop". Stop revokes the grant and ends the stream (fork:
  `cmux_browser_stop_capture(browser_id, kinds)` -> `MediaStreamManager::StopMediaStreamFromBrowser` for the
  WebContents' streams).

## 10. What stays with cmux's own identity

- **Notifications.** A notification is shown and grouped under the app that posts it and clicking it activates
  that app; under the helper it would read "cmux NIGHTLY Helper" with the helper's icon and a click would not open
  cmux. Pages' notifications already reach the person as cmux's own banners (`BrowserWebNotificationScript`,
  DesktopNotifier asks once as the app), and Chromium's own bridge is off (`B/CEF/CEFSwitches.swift:103-117`,
  `disable-features=SystemNotifications`). No change.
- **Passkeys.** `ASAuthorizationController`'s browser passkey flow needs the
  `com.apple.developer.web-browser.public-key-credential` entitlement, which belongs to the app's bundle id, and
  its sheet anchors to the requesting window, which is cmux's (`B/WebKit/WebKitPasskeyAuthorization.swift:4-11`,
  plans/cmux-next/agent-browser-passkey-DESIGN.md). A helper has neither. No change.
- **Keychain** (cmux Safe Storage), **Files and Folders** (downloads, the open panel), **Local Network**: the
  person's own actions in cmux's windows; no change.

## 11. Shipped builds and follow-ups

- **NIGHTLY and Release today.** `<app> Helper` already ships, Developer ID signed and notarized with the app, so
  this design ships with the next fork engine and app build. It adds to the helper: the Info.plist usage strings
  (camera, microphone, location, screen capture) and the hardened runtime entitlements
  `com.apple.security.device.camera`, `com.apple.security.device.audio-input` and
  `com.apple.security.personal-information.location`, and the notices entry stays `rust-cmux-cli`.
  - Slice 2 (location) adds the location usage strings to every helper (`bundle-screen-sharing-helper.sh`: English in
    its Info.plist, every other language from `Resources/ScreenSharingHelper/InfoPlist.xcstrings` in
    `<lang>.lproj/InfoPlist.strings`) and `scripts/cmux-next/screen-sharing-helper.entitlements` (location only),
    which a build signed with a real identity applies with the hardened runtime. Camera and microphone join both in
    slice 3.
  - The PR that moves the engine pin to API 42 also has release signing apply that file: `sign-cmux-bundle.sh` step 2,
    the Linux release signer (`scripts/ci/release-signer/sign-app.sh`, the helper's executable in `ent`), and the
    team-signed helper `cmux app try` swaps in (`cmux-tui-team-signed.yml`, `screen_sharing_helper_release.py`). Until
    then a shipped helper never runs CoreLocation (it has no `browser-capture`), so it needs no entitlement, and
    release signing stays as it is.
- **A build with no helper** (a local build with no cached helper binary) or **a fork below API 42** keeps today's
  path: capture in cmux, `BrowserSystemCaptureGate`, cmux's own grants and its restart text.
- **The helper's `browser-capture` feature is turned on with the engine.** Slice 1 lands the worker, the shim and
  the app with the shipped helper built as before (`build-screen-sharing-helper.sh` and `nightly_pr_build.py` keep
  `link computer-use`), so a NIGHTLY on an engine below API 42 carries no new helper code. The change that moves the
  engine pin to an API 42 build also adds `browser-capture` to those two lists (one PR, so neither lands alone). An
  API 42 engine with a helper that lacks the mode refuses the page's share with the "helper didn't start" notice;
  nothing crashes, and nothing falls back to capture in cmux.
- **cmux Remote in Release** needs, before `CMUX_NEXT_EMBED_CMUX_REMOTE_IN_RELEASE=1` can be set: its third-party
  notices section (WebRTC, the Computer Use engine), the load-command check (`verify-bundle-load-commands.sh`) run
  on the embedded bundle, Developer ID signing and notarization in the release signer, and Computer Use moved
  back to it (else two identities). Until then shipped builds use `<app> Helper`, which is the shared helper there.
- **F1, DEV gap:** a pinned, team-signed DEV Helper like cmux Files (dev), about 2 days.
- **F2:** the capture service in cmux Remote (`libcmux_browser_capture.dylib`, `worker browser-capture`), for
  builds that opt in to cmux Remote. About 3 days after slice 3.

## 12. Fork changes (API 42)

| Change | Files (157) | Slice |
| --- | --- | --- |
| `cef_cmux.h` API 42: `cmux_set_external_capture_handler(start, stop, ctx)`, `cmux_browser_set_display_capture_source` (display capture with a grant id), `cmux_external_capture_frame`, `cmux_external_capture_error`, `cmux_browser_stop_capture` | `include/cef_cmux.h`, `libcef/browser/cmux_api.cc` | 1 |
| `CmuxExternalCaptureDevice` and its creation for `cmux-external:` ids | new `libcef/browser/media/cmux_external_capture_device_mac.{h,mm}`; patch `content/browser/renderer_host/media/in_process_video_capture_device_launcher.cc` | 1 |
| display capture device id from the grant | `libcef/browser/media_access_query.cc:206-218` | 1 |
| `CmuxGeolocationSource` and its install | new `libcef/browser/geolocation/cmux_geolocation_source.{h,mm}`; `libcef/browser/chrome/chrome_browser_main_extra_parts_cef.cc` | 2 |
| capture grants once | `libcef/browser/permission_prompt.cc:145-150` | 2 |
| camera through the in-process launcher, enumeration from the embedder | patch `video_capture_provider_switcher.cc:33,75` | 3 |
| `CmuxExternalAudioInputStream` | patch `content/browser/media/audio_input_stream_broker.cc:124`; new `libcef/browser/media/cmux_external_audio_input_stream.{h,cc}` | 3 |

The fork changes are manaflow-ai/cef#59 (draft, branch `cmux/in-tree-external-capture`, on `cmux/8103-cmux48` at
API 39). The landing lane, which owns the Chromium 157 line's numbers, gave it 42 (40 and 41 are page-sync's). The
cmux shim binds the calls only when `cmux_cef_api_version() >= 42` (a symbol alone is not the contract) and keeps
today's path below it. Shutdown: the fork keeps its handler through `CefShutdown` (it ignores a change after
`CefInitialize`), so the shim sets its own flag in `ForgetCaptures`, before `CefShutdown`, and its handler, frames
and calls do nothing from then on; the fork drops the embedder's frame, error and location calls once its main
message loop has ended (`PostMainMessageLoopRun`).

The app's side (slice 4) as built: the shim delivers the worker's lines through a callback passed to
`cmux_shim_capture_prepare` (a small adapter hops to the main actor), not a shim event; the capture controller
(`CEFPageCapture`) is one instance the App's `BrowserSharedStores` builds with the helper's lookup
(`MacScreenHelper.pageCaptureHelper`), never a static; and the grant probe runs once per activation from the App's
one `didBecomeActive` loop, with no observer of its own.

## 13. Slices and proof

| Slice | What | Behavior test (real boundary) |
| --- | --- | --- |
| 1 | worker `__browser-capture` with display/window capture, consent, Mach rendezvous; shim client; fork 7.1 | the real helper started disclaimed by a test client playing the app: refuses no token, a forged token, a reused token and a non-cmux peer; with a token sends IOSurfaces; stops on stop, on EOF; `responsible_pid` of the worker is itself; tccd's `AUTHREQ_ATTRIBUTION` names the helper |
| 2 | location | the same client: a location start without a token is refused; with one, fixes arrive; tccd/locationd attribute to the helper |
| 3 | camera and microphone | frames and audio from the worker's devices; attribution |
| 4 | app wiring: prompt bar text, held request until grant, indicator (new UI: two variants for review first), Stop | live on a leased capture Mac with a fork build: a page's getDisplayMedia, grant in System Settings, no cmux restart (cmux's pid unchanged), a second DEV tag does not ask again, video |
| 5 | cmux Remote hosting (F2) | the same tests through cmux Remote's app socket |
