# iPhone Use

Agents see and drive iPhones (simulators and real phones) the way Computer Use drives Mac apps
(`plans/cmux-next/computer-use.md`) and browser use drives pages. It builds on the phone tab
(`plans/cmux-next/phone.md`, `simulators-DESIGN.md`): `PhoneService` in the app already lists phones, streams
simulators and sends simulator input; the `phone.*` actions are already CLI commands and `app_phone_*` MCP tools.

Everything is in house: no third-party service or app. Private Apple APIs are fine (cmux ships outside the App
Store).

## What an agent gets

A tool family in the cmux MCP server, folded into `cmux_exec` code mode as `ip.*` (like `cu.*`), and listed as
`ip_*` tools. It drives **real iPhones connected to this Mac only**; simulators are Computer Use's (`cu_*`). Without
`phone` a call uses the only connected iPhone and refuses (`ip.no_iphone`) when none is, never falling back to a
simulator; a simulator's id or name is refused (`ip.simulator`) (2026-12-11: an agent asked to "use iPhone Use"
drove a simulator). The app side (`phone.*` actions, phone tabs) still serves simulators.

| Tool | Does |
| --- | --- |
| `ip_list_phones` | The real iPhones connected now: id (`dev:<udid>`), name, model, state, which inputs work |
| `ip_status` | One phone: booted/connected, screen size in points, driver in use, policy for it |
| `ip_screenshot` | The screen as an image (scaled so 1 image px = 1 point unless `full`) |
| `ip_get_ui_tree` | The front app's accessibility tree (role, label, value, frame in points) |
| `ip_tap`, `ip_double_tap`, `ip_long_press` | At `x`,`y` points, or at an element from the tree (`element`) |
| `ip_swipe`, `ip_drag` | From/to points, duration |
| `ip_type_text`, `ip_press_key` | Text into the focused field; return, delete, escape, arrows, with modifiers |
| `ip_press_button` | home, lock, volume-up, volume-down, siri, app-switch |
| `ip_open_url`, `ip_launch_app` | Deep links and apps by bundle id |
| `ip_wait`, `ip_batch` | Wait for settle; several steps in one call |

Shared arguments, as in Computer Use: `phone` (id; default: the only connected iPhone; with several, the app's
default when it is one of them, else the call asks which), `observe` (an acting tool returns a screenshot after it settles; default on, off inside scripts),
`driver` (real phones: `xctest`, `bluetooth`, `mirroring`; default the first ready one).

## Layers

1. **Tools (Rust, cmux-tui)**: the `ip` family is first-party in `cmux mcp serve` (no separate worker: the app
   already owns the phones). Each tool runs the app's `phone.*` action over the socket (`action.run`), adds the
   observe screenshot, and returns images as Computer Use does. The guide `cmux.docs("ip")` and the
   `skills/cmux-iphone-use/` skill tell agents the loop: screenshot or tree, act, verify.
2. **Actions (Rust catalog + Swift handlers)**: `phone.*` in `cmux-action-catalog` gains what the table needs
   (double tap, long press, drag, press key, the `driver` argument, element targets). `PhoneHandlers.swift` binds
   them to `PhoneService`.
3. **Policy (Rust, `cmux-phone-core`)**: setting `iphoneUse.mode` = `off`, `askEveryTime`, `approvedPhones`,
   `fullAccess` (default `approvedPhones`, simulators approved). A `SettingDescriptor`, so palette, CLI and MCP
   all set it. An ask shows an approval prompt in the app (Allow Once / for this Session / Always / Deny), as
   Computer Use's does; the decision function is Rust.
4. **Seeing it happen (Swift + webviews)**: while an agent drives a phone, its tab shows a touch ripple at each
   tap and a banner "An agent is using this iPhone" with Stop; the sidebar row shows the drive indicator
   (`SidebarPresence.Activity`, drive `.phone`); the menu bar Computer Use list includes it. Chat tool cards
   render `ip_*` calls with their screenshots (`webviews/.../computerUseCalls.ts` beside `cu_`).
5. **Backends**: simulators through SimulatorKit HID (exists) and a new accessibility tree from CoreSimulator's
   private accessibility bridge (`AccessibilityPlatformTranslation`, as idb does). Real phones through
   `IPhoneDeviceDriver` (`CmuxNextPhone/IPhoneDeviceDriver.swift`; registry: `IPhoneDriverRegistry.swift`), three drivers built side by side:
   - **xctest**: a UI-test runner app cmux installs on a phone in Developer Mode; XCTest's event synthesis
     (`XCUIDevice`, `XCSynthesizedEventRecord`) for touches and keys, `XCUIScreen` for screenshots, the
     snapshot API for the tree; the Mac talks to it over USB (usbmux / CoreDevice tunnel).
   - **bluetooth**: the screen over USB as a capture device (CoreMediaIO's screen capture devices, as QuickTime
     does); input as a Bluetooth HID pointer and keyboard the Mac presents, which AssistiveTouch follows. No
     Developer Mode, nothing installed on the phone.
   - **mirroring**: macOS's iPhone Mirroring window: ScreenCaptureKit for the frames, pointer and key events
     posted to its process (never activating it).
   - **System permissions are asked once, by the process that already holds them.** Computer Use runs in a
     helper (`cmux-screen-sharing __computer-use-worker` in release builds, the cmux Remote worker
     `CmuxRemoteComputerUse` in DEV) that already has Screen Recording and Accessibility, granted through
     the existing onboarding (`CmuxNextOnboarding/Model/ComputerUse*`, `ComputerUseSetup.swift`,
     `PermissionKind`). Every driver step that needs a TCC grant (screen capture, posting events, the camera-class
     capture device, Bluetooth) runs in that same helper, reached the way the app reaches Computer Use, so the
     person never sees a second prompt for a grant they already gave. A grant the helper does not have yet
     (Bluetooth, Camera) joins the same setup flow and permission list, not a new one.
6. **Judging**: `scripts/iphone-use/judge` runs one task list on every ready driver (and a simulator) and reports
   per-step latency, success, screenshot time, tree quality and setup steps. The winner becomes the default
   order; the others stay selectable.
7. **iPhone app**: the phone app shows when an agent drives a phone in a workspace and can stop it; its own
   parity row lives in `cmux-next-ios/verify/parity-mac/2026-12-11-iphone-use.md`.

## Rules for anyone building it

- Never take the Mac user's focus; no HID-level synthetic events on the Mac. iPhone Mirroring is driven by
  events posted to its pid, never by activating it.
- Real-phone work uses only two phones, the owner's OK for this task: the foldable (`00008160-001074203A080036`)
  and the iPhone 16 Plus (`00008140-001E3C840E8B001C`). Each has its own lock: `mkdir
  /tmp/iphone-use-<udid>.lock` before you drive it (if it exists, another agent holds it: use the other phone or
  retry later), `rmdir` it when done, and hold it for minutes, not hours. Never touch any other phone.
- No sending messages, purchases, or account changes on the real phone; test inside Settings, Notes drafts,
  Safari, and cmux's own app.

## bluetooth driver: what was measured (2026-12-10, macOS 27.0.1, iOS 27.2 iPhone 16 Plus)

Code: `cmux-tui/crates/cmux-phone-core/src/bluetooth_hid.rs` (report map, SDP record, input plans, calibration fit,
display size; ops `bluetooth_hid_record`, `bluetooth_hid_plan`, `bluetooth_hid_fit`, `bluetooth_display_points`)
and `Packages/macOS/CmuxNext/Sources/CmuxNextPhone/Drivers/Bluetooth/` (Swift glue only).

- **HID over GATT is refused**: `CBPeripheralManager.add` of service 0x1812 (also 0x180F, 0x180A) fails with
  CBErrorDomain 8, "The specified UUID is not allowed for this operation".
- **Classic HID works through CoreBluetooth's private `CBClassicManager`**: `addServiceWithData:` publishes an SDP
  record in bluetoothd's own element form (type u8, size u16 LE, integers/UUIDs as 4 LE bytes, sequences carry
  their child count; read back from a paired keyboard's `CBClassicPeer.sdpRecordData`). It answers 0 (and logs
  "Failed to parse attributeID") for standard big-endian SDP bytes. The client-side `tccApproved` flag must be set
  (bluetoothd already approved the session). bluetoothd then publishes PSM 0x11 and 0x13 for the session.
- **Connect**: `retrievePeerWithAddress:` + `connectPeer:options:@{}` (nil options throws) to the phone's
  Bluetooth address (lockdown `BluetoothAddress` over USB), then `openL2CAPChannel:` 0x11 and 0x13 at once: an ACL
  link that opens no profile is dropped by the phone after about 1.1 s. No prompt on the phone for a phone already
  paired with this Mac. Connect to both channels open: 1.2 s.
- **Keyboard**: works with nothing enabled on the phone (typing, Escape, arrows, Command shortcuts such as
  Command-[ back, Command-F search). 20 characters typed in 0.69 s, all correct. Command-H does not go Home on an
  iPhone. Measured on iOS 27.2 (2026-12-11): Command-Space opens Spotlight only on the Home screen (inside an app it
  does nothing) and even there SpringBoard drops it often right after the home gesture, so the driver taps the Home
  screen's Search pill instead. Spotlight keeps its last query (typing appends: clear it first) and needs about a
  second for results before Return opens the top hit (Return earlier searches the web). After an app is opened from
  Spotlight, Home brings Spotlight back with the query; Escape closes it. Command-N does nothing in Notes (its
  compose button does). Settings reopens where it was left, including its search, which neither Escape nor
  Command-[ leaves (its Cancel button does). Consumer usages (AC Home 0x223, volume) do nothing: the phone keeps
  the cached map without the consumer report. Secondary pointer button: nothing.
- **Pointer**: needs AssistiveTouch on. iOS keeps the HID report map it read at the first HID connection from a
  Mac's Bluetooth address: this phone had cached another app's map (pointer = report 2, 32 button bits, X/Y
  absolute 0...32767), so cmux uses that exact layout. AssistiveTouch follows the absolute pointer one to one:
  9 targets across the screen landed 0.24 pt from target (the cursor's centroid; `/tmp/iphone-use/bt/calibration.json`).
  A tap is press 50 ms and release. Home is a pointer drag up from the bottom edge, but only when the cursor rests at
  the edge first (300 ms) and the press is held before the drag (100 ms): a plain swipe that presses with the
  first move is often read as a touch on the app, the app stays up (the cause of the judge's "Home did nothing").
  Even so one gesture in two or three is missed; the caller checks the screen and repeats. A HID digitizer (touch)
  collection, which would need no AssistiveTouch, is not tried: iOS reuses the report map it cached for this Mac, so
  a new collection needs the phone to forget and re-pair the Mac (a person's step).
- **Screen**: the CoreMediaIO screen capture device appears (`kCMIOHardwarePropertyAllowScreenCaptureDevices`, an
  external muxed `AVCaptureDevice` named like the phone's lockdown `DeviceName`). On 2026-12-11 it delivered no
  frames ("StartStream throwing valeria connection not seen"); on 2026-12-19 (macOS 27, iPhone 16 Plus on iOS 27.2,
  Camera already granted) it did: the device 0.4 to 0.9 s after allowing, the first frame 0.9 to 2 s after the session
  starts, then about 39 fps at 1290x2796, about 36 ms from frame time to delivery, no drops. The Computer Use worker
  now runs it (`cmux-computer-use` `iphone_capture`): one session per phone, started on demand, stopped once no pane
  watches and no still was asked for a while. A still is the newest frame (tens of ms) against 1.05 to 2.2 s for a
  CoreDevice still; the phone pane shows the frames as video. The capture device carries no UDID, so it is matched by
  the lockdown name (unique among capture devices) plus the frame's shape against the phone's points. The fallback
  is the Cable helper's session still, then `devicectl device capture screenshot` (0.65 to 0.83 s, 1290x2796).
  `devicectl device capture screen-record` is refused for this phone ("Screen Recording is not supported").
- **Developer Mode and devicectl** (2026-12-11): `devicectl device process launch` and `devicectl device capture
  screenshot` are both served from the developer disk image: its launchd plists list `dtappserviced`
  (`com.apple.coredevice.feature.launchapplication`) and `dtscreencaptured` (`...capturescreenshot`) as
  `RemoteServices`, and iOS mounts that image only with Developer Mode on. So both need Developer Mode; without
  it the bluetooth driver's screen is the capture device alone (no frames on iOS 27.2 above) and apps open by
  keyboard: `bluetooth_launch.rs` (`bluetooth_hid_launch_plan`: Home, Escape, tap the Search pill 160 pt above the
  bottom, Command-A, Delete, the name, Return; a page: Safari, Command-L, the URL). The driver tries devicectl's
  launch first (about a second) and replays that plan when it is refused.
- **Setup steps (readiness)**: (1) the phone is wired and trusted (lockdown), (2) Bluetooth-paired with this Mac
  once (the phone's Bluetooth settings; a human tap), (3) AssistiveTouch on for the pointer (Settings >
  Accessibility > Touch > AssistiveTouch; the keyboard can drive this with VoiceOver on, which `devicectl device
  settings voiceover --enable` turns on). A phone that never met a HID app on this Mac reads cmux's own map.
  (4) for the live screen, Camera allowed for the Computer Use helper (a person's step). Capturing never asks:
  without the grant `capture` refuses `permission` and the pane and screenshots use stills. Settings > iPhone Use
  shows it in Cable as the Live screen row (2026-12-20): the helper's `camera_status`, read with the rest of the
  status, never asking, and one button the person presses, `phone.allowCamera` (palette or the page's HID-backed
  click only; CLI, MCP, scripts, other devices and the control socket are refused). While the grant is undecided
  it is Allow Camera, which sends `camera_request` (`requestAccessForMediaType:`, macOS's one dialog, waited on up
  to 15 s); once Camera was turned off macOS never asks again, so it is Open Camera Settings (Privacy & Security >
  Camera). Before this, the helper's Info.plist had no `NSCameraUsageDescription` and nothing asked, so on a Mac
  that never granted it the helper was never listed under Camera and the live screen could not be turned on.

## cable driver: paste and the app switcher (2026-12-20, iOS 27.2 iPhone 16 Plus)

- **Paste**: text no key types, or longer than 200 characters, goes on the phone's pasteboard (`devicectl device
  pasteboard copy`), then Command-V (`cable.rs` plans it, `CableIPhoneDriver.paste` runs it). The pasteboard keeps
  the pasted text: unless the app is set to Paste from Other Apps > Allow, iOS asks "Allow Paste" first and pastes
  only once someone taps Allow, after any restore the driver could time, so restoring the old text pasted that
  instead. One devicectl call per paste.
- **App switcher** (`app-switch`): a 250 ms flick from the bottom edge to y 0.45 that rested 600 ms went Home 6 of 6.
  A slow drag to y 0.6 held still (one move, then nothing for 700 ms) opened the switcher as the helper process's
  first gesture but went Home about 4 times in 5 once that process had sent any other drag (the app keeps one helper
  and session). The plan: down at the bottom edge's middle, 16 moves 20 ms apart up to y 0.6, then the hold as 11
  moves 60 ms apart that wobble by 0.002 of the height (a finger's tremor), then the lift at y 0.6 (29 events,
  996 ms, every event `edge: bottom`). After a scroll in the same helper it opened the switcher 9 of 9 (with a drift
  up or down instead of the wobble as well). Home stays the Home button.

## Driver registration and helper routing

`IPhoneDriverWiring.register` (`CmuxNextPhoneActions/IPhoneDriverWiring.swift`) registers all three drivers on the
app's one registry at launch (from `PhoneHandlers.bind`); the registry keeps `IPhoneDriverKind` order (xctest,
bluetooth, mirroring) whatever order they register in.

- **xctest** runs in the app (`IPhoneDriverKind.xctestDriver(developerDirectory:)`): devicectl and usbmux need no
  TCC grant.
- **mirroring** and **bluetooth** keep their planning in the app (geometry and gesture plans; `cmux-phone-core`'s
  `bluetooth_hid_plan`, lockdown reads, devicectl) and send everything that needs a grant to the Computer Use worker,
  the same way: app `CmuxRemoteService.iphoneMirroring` / `.iphoneBluetooth` -> daemon `remote-host-call
  computer_use.iphone_mirroring` / `computer_use.iphone_bluetooth` (`remote_host_command.rs`: the verified app only,
  known ops only) -> cmux Remote host (`RemoteHost.swift`) -> worker control line `iphone-mirroring` /
  `iphone-bluetooth` (`WorkerWire.swift`) -> `IPhoneMirroring` / `IPhoneBluetooth` in `CmuxRemoteComputerUse`.
- mirroring that is not running reads as ready: the first screenshot or action sends `launch {wait_ms}`, which
  starts iPhone Mirroring hidden and inactive (Launch Services, never fronted) and answers its window once its prompt
  settles, woken by the app's accessibility notifications. `window` and `screenshot` carry `prompt_kind` (`none`,
  `in_use`, `unlock`, `connect`, `unknown`); `perform` refuses a window that shows no phone (`mirroring_in_use`: the
  phone is unlocked and in use, the tab says "Lock the iPhone to mirror it."; `mirroring_not_connected`).
- bluetooth ops: `start {record}` publishes the HID record once (`ClassicHIDDevice`), `connect {address}` opens the
  HID channels (waits at most 4 s), `write {steps: [{report, after_ms}]}` writes a planned gesture's reports with its
  timing (bounded: 4000 steps, 16-byte reports, 10 s per gap, 15 s in all, inside the daemon's 20 s host call), `capture {udid, device_name, path, points?, wait_ms?}` writes the newest frame of the
  phone's capture session, `capture_watch {udid, device_name, points?}` answers the loopback port and secret its
  frames stream on (the phone pane, `IPhoneLiveStream`). The app (`IPhoneLiveCapture`, `CableLiveScreen`) falls back
  to stills on any refusal (`capture_no_device`, `capture_ambiguous`, `capture_mismatch`, `capture_no_frame`,
  `permission`, or an older helper's `bad_request`).
- The worker's refusal codes (`permission`, `bluetooth_unavailable`, `bluetooth_not_connected`, `capture_no_frame`,
  `remote_host_unavailable`) become one setup sentence (`BluetoothIPhoneDriver.readiness(for:)`); the phone tab shows
  only `PhoneErrorCopy`'s one sentence, the detail goes to the log.
- cmux Remote's Info.plist carries `NSBluetoothAlwaysUsageDescription` and `NSCameraUsageDescription`
  (`build-cmux-remote-dev.sh`). The Screen Sharing helper (`<app> Helper.app`, which runs the worker in fleet dev,
  NIGHTLY and Release builds) carries `NSBluetoothAlwaysUsageDescription` and, since 2026-12-20,
  `NSCameraUsageDescription` (`bundle-screen-sharing-helper.sh`, localized from
  `Resources/ScreenSharingHelper/InfoPlist.xcstrings`); until then it had no Camera string, so macOS never asked
  for or listed it. Under the hardened runtime Camera also needs `com.apple.security.device.camera`:
  `screen-sharing-helper.entitlements` has it, but release signing (`sign-cmux-bundle.sh` step 2, the Linux release
  signer, the team-signed helper) still signs the helper with no entitlements, so a NIGHTLY or Release helper's
  Camera stays refused until those apply that file (ad hoc DEV builds have no hardened runtime and need none).

Still open:

1. The pinned signed cmux Remote (`scripts/cmux-next/cmux-remote-dev.pin.json`) predates the mirroring and bluetooth
   ops: a DEV build embeds the old helper, which answers `unknown_method` (the drivers read "Turn on Computer Use")
   until the helper is rebuilt, signed and re-pinned (`build-cmux-remote-dev.sh`, `sign-cmux-remote-dev.sh`).
2. Done for bluetooth (2026-12-11): builds with no cmux Remote (fleet dev, NIGHTLY, Release) run Computer Use in
   `cmux-screen-sharing __computer-use-worker`, whose worker now serves `iphone-bluetooth`
   (`cmux-computer-use/src/iphone_bluetooth.rs`, the wire; `platform/macos/iphone_bluetooth.rs`, the same
   `CBClassicManager` calls as `ClassicHIDDevice`, CoreBluetooth loaded at run time), and the daemon sends
   `computer_use.iphone_bluetooth` to its own worker when it runs one. The Bluetooth grant is the helper's
   (`NSBluetoothAlwaysUsageDescription` in `bundle-screen-sharing-helper.sh`). Its `capture` and
   `capture_watch` run the phone's capture session under the helper's Camera grant (never asked by a capture:
   without it they refuse `permission`, and the app takes stills); `camera_status` reads it and `camera_request`
   asks, only for the person's Allow Camera (`cmux-computer-use/src/iphone_capture/camera.rs`).
3. Bluetooth and Camera do not show as rows in `PermissionKind` and the Computer Use setup; Settings > iPhone Use
   has Allow Bluetooth and Cable's Live screen row (Allow Camera, Open Camera Settings), and macOS asks the helper
   for Bluetooth on first use. The private classic manager never prompts: for a process macOS has not asked, TCC's preflight is
   "not determined" and bluetoothd answers the classic session "Unsupported" (2026-12-12, `iphone-use-preview6`). So
   the worker reads `+[CBManager authorization]` first: not allowed is the `permission` refusal (Allow Bluetooth),
   and not yet asked also starts a public `CBCentralManager`, whose first use shows macOS's Bluetooth prompt.
