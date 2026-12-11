# iPhone Use

Agents see and drive iPhones (simulators and real phones) the way Computer Use drives Mac apps
(`plans/cmux-next/computer-use.md`) and browser use drives pages. It builds on the phone tab
(`plans/cmux-next/phone.md`, `simulators-DESIGN.md`): `PhoneService` in the app already lists phones, streams
simulators and sends simulator input; the `phone.*` actions are already CLI commands and `app_phone_*` MCP tools.

Everything is in house: no third-party service or app. Private Apple APIs are fine (cmux ships outside the App
Store).

## What an agent gets

A tool family in the cmux MCP server, folded into `cmux_exec` code mode as `ip.*` (like `cu.*`), and listed as
`ip_*` tools:

| Tool | Does |
| --- | --- |
| `ip_list_phones` | Phones this Mac sees: id (`sim:<udid>`, `dev:<udid>`), name, model, state, which inputs work, real-phone drivers and their readiness |
| `ip_status` | One phone: booted/connected, screen size in points, driver in use, policy for it |
| `ip_screenshot` | The screen as an image (scaled so 1 image px = 1 point unless `full`) |
| `ip_get_ui_tree` | The front app's accessibility tree (role, label, value, frame in points) |
| `ip_tap`, `ip_double_tap`, `ip_long_press` | At `x`,`y` points, or at an element from the tree (`element`) |
| `ip_swipe`, `ip_drag` | From/to points, duration |
| `ip_type_text`, `ip_press_key` | Text into the focused field; return, delete, escape, arrows, with modifiers |
| `ip_press_button` | home, lock, volume-up, volume-down, siri, app-switch |
| `ip_open_url`, `ip_launch_app` | Deep links and apps by bundle id |
| `ip_boot`, `ip_wait`, `ip_batch` | Boot a simulator; wait for settle; several steps in one call |

Shared arguments, as in Computer Use: `phone` (id; default: the phone the agent's workspace shows, else the only
booted one), `observe` (an acting tool returns a screenshot after it settles; default on, off inside scripts),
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
   `IPhoneDeviceDriver` (`CmuxNextPhone/IPhoneDeviceDriver.swift`), three drivers built side by side:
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
- Real-phone work uses only the foldable (`00008160-001074203A080036`, the owner's OK for this task). Hold
  `mkdir /tmp/iphone-use-foldable.lock` while you drive it, remove it after; never touch other phones.
- No sending messages, purchases, or account changes on the real phone; test inside Settings, Notes drafts,
  Safari, and cmux's own app.
