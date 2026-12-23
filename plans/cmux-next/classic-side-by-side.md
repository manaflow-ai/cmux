# cmux Classic's windows inside cmux

Request (2026-12-22): people moving from Classic want to keep using it for a few more days. One app, one bundle id
(`com.cmuxterm.app`): File > New Classic Window opens Classic beside the new windows, on the data it already had.

## How it works

macOS runs one app per bundle id, so Classic runs inside this app's process, as a loadable bundle:

    cmux.app/Contents/PlugIns/CmuxClassic.bundle
      Contents/MacOS/CmuxClassic          Classic's program, built as a library
      Contents/MacOS/cmux-classic-worker  runs Classic's own worker processes (paste, sidebar, Simulator)
      Contents/Resources                  Classic's CLI, pages and helpers, from its last release

- `scripts/cmux-next/classic/build.sh` checks out Classic's last release (v0.65.2.2, pinned), applies `embed.patch`,
  compiles it, and takes everything that is not the program from that release's disk image (pinned by SHA-256).
- `ClassicWindows` (Swift host) loads the bundle on the first New Classic Window. An app that never opens one loads
  nothing. The two sides meet in one Objective-C protocol, `CmuxClassicEntryPoint`.
- `Bundle.main` is still cmux, so Classic finds its preferences, session file, history, sign-in and socket under the
  names it always used. Nothing is copied or converted.

## Who owns what

| Thing | Owner |
| --- | --- |
| App delegate, updates, crash reports, Dock icon and badge, links, file types, Services | cmux. Classic's own are off. |
| Events | A Classic window's events go straight to AppKit; cmux's shortcuts do not see them (`CmuxApplication.isClassicWindow`). |
| Menu bar | Classic's while a Classic window is key, else cmux's. `NSApp.windowsMenu` stays cmux's, because macOS adds its rows again each time it is set; Classic's Window menu copies them (`ClassicWindowMenu`). |
| Quit | cmux asks first, then Classic saves, asking only when one of its terminals is busy ("Never" in its settings still means never). A Cancel in either keeps both open. Restart to Update asks too, and Update When Idle waits while a Classic terminal is busy. |
| Dock click | The window that was in front, from either side. |
| Sign-in return | The side whose sign-in the link answers, by the state it issued (`startedSignIn(returning:)`). |
| Dock icon with no window open | A Classic window counts as a window: background mode ends before one opens, and may start again once none is left. |
| Notification click | The side that posted it, by category: Classic takes the notification center's delegate and passes on what is not its own. |
| Classes made at run time | Classic's get a `CmuxClassic_` prefix (`classicAllocateClassPair`): each side has its own libghostty, and both name their layer class `IOSurfaceLayer`. Without it the side that opens a terminal second draws nothing. |
| Process environment | Nobody writes it after launch: cmux's libghostty holds it (`ProcessEnvironmentGuard`). |
| Sign-in | Shared: one Keychain item, as cmux already did on purpose. Signing out in one signs out the other. |
| Preferences | One domain. The keys both use are the sign-in's, the update settings', telemetry and language, and they mean the same. |
| Control socket | Classic's stays Classic's, so its CLI and hooks work in its terminals; cmux's is `~/.local/state/cmux-next/cmux.sock`. In a build with another id both would be one path, so Classic adds `-classic`. |
| Settings file | Classic reads `~/.config/cmux/cmux.json`; cmux reads `~/.config/cmux-next/`. |

## What Classic does not do here

- Updates, the menu bar icon, the system-wide shortcut, the Dock icon choice, Computer Use's helper app and the Cloud
  tunnel extension: cmux has its own, or they need an app of their own.
- The Dock badge, and its own usage statistics and crash reports.
- Pairing with an iPhone: the Mac's pairing is cmux's.
- On macOS 14.0 to 14.3 the menu bar stays cmux's while a Classic window is key. Classic's shortcuts still work.

## Limits to know

- One process: a crash in Classic closes cmux too. cmux's terminals run in its daemon and survive; Classic's end, as
  they did when Classic crashed.
- Classic does not open while another copy of cmux runs under the same id: both would save one session file.
- cmux brought Classic's workspaces over at the first launch. The same agent chat resumed on both sides has two
  writers, so use it on one.

## Alternatives

| | One bundle id | Cost |
| --- | --- | --- |
| **In this process** (this) | Yes | A patch on a frozen release. A crash is shared. |
| Classic as a second app inside cmux, with its own id | No | Two Dock icons, a copy of the data, a new sign-in. |
| `open -n` on an old copy | Yes, but both write one session file and socket, and the old copy updates itself to v2 | Can lose data. |
| Separate download | Needs its own id too | Same as a second app, and people must find it. |

## Ending it

Remove the two `cmux Classic` steps in `release.yml`: the menu row goes with the bundle, and Classic's data stays.
Dev builds carry Classic only with `CMUX_NEXT_CLASSIC=1` or a tag that starts with `classic-`, on a Mac builder.
