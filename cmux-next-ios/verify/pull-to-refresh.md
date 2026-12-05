# Pull to refresh under the pull-down search

The Workspaces list has the pull-down search drawer (`cmuxMobilePullDownSearch`: the native
navigation-bar drawer, tucked under an inline title on launch) and pull to refresh. Reported
2026-11-13 from an iPhone on iOS 27.2: the pull looked distorted, "fighting with the search bar".

## What UIKit did

Measured per frame with the list rig's pull trace (below) on the iPhone 17 Pro Max simulator,
iOS 27.0, with the app built by Xcode 27.0 and by Xcode 26.6 (the same in both):

| Moment | Search field (window y) | Refresh control | List offset |
| --- | --- | --- | --- |
| Pulling | stays at 116 while the bar stretches below it | inside `UIKitNavigationBar`, frame 116 to 176: behind the field | follows the finger |
| Refresh starts | jumps to 176 in one frame | still 116 to 176, now visible above the field | continuous |
| Refresh ends | jumps back to 116 in one frame | | jumps 60 pt up the next frame, then the drawer sometimes collapses over the first row |

When a list is its screen's content scroll view and the search drawer can collapse
(`hidesSearchBarWhenScrolling`, the drawer's `.automatic` mode), UIKit moves the list's
`UIRefreshControl` into the navigation bar, between the title and the drawer. That layout
works with a large title (the title and the field move down with the pull). With an inline
title the drawer stays pinned, so the control is drawn behind the field until the refresh
starts and the bar makes room for it in one frame.

Variants tried on the same rig:

| Variant | Refresh control lives in | Result |
| --- | --- | --- |
| `UIRefreshControl` added as a plain subview | the navigation bar | same jumps |
| list not registered as the content scroll view | the list | smooth, but the drawer no longer collapses or tucks |
| drawer always shown (`.always`) | the list | smooth, but no tucked search |
| large title | the navigation bar | smooth (title and field move with the pull), a different page design |
| switching `hidesSearchBarWhenScrolling` off at the top | the navigation bar | no change |

## The fix

`ListPullToRefresh` (CmuxMobileDesign) replaces `UIRefreshControl` on the Workspaces list (and on
every list that pulls to refresh: Home's Chiefs list, PagedList). It keeps its wheel in the list, under
the search field. The pull uses the numbers UIKit's control uses when it stays in a list (the
always-shown drawer variant): 8 ticks, 30 pt across, that fill in clockwise as the list is
pulled, and a refresh at 186 pt of pull. VoiceOver's three-finger scroll at the top still
refreshes.

The refresh never moves the rows. Once it starts, the wheel turns `overlayCenter` (30 pt) under the
search field, over the rows. When the finger lifts, the rows spring back to their own top under it.
It stays there while the list scrolls, then shrinks away where it is.

The wheel is all it draws, as `UIRefreshControl`: no glass, blur, fill or shadow behind it, pulled,
turning or shrinking. Until 2026-12-04 a 40 pt Liquid Glass circle (`UIGlassEffect`) faded in under
the turning wheel. Aziz's iPhone recording (build 72af8318, 2026-12-03: "a weird glass circle
background somewhere behind the spinner") shows it for the first 15 frames (0.25 s at 60 fps) of each
refresh, then gone in one frame while the wheel kept turning: a second refresh had started under the
same held finger, and its glass was still fading in. One pull now starts one refresh; a refresh that
ends while the finger still holds the list past 186 pt shows nothing more until the finger lifts or
the list is back at its top.

Until 2026-12-03 the refresh held a 60 pt slot open above the rows while it ran, as UIKit's own
control does. That moved every row down 60 pt when the finger lifted, and back up, on a spring,
when the refresh ended. Aziz's iPhone recording that day ("there's always a weird loading spinner
at the top") showed the rows shifting under it on every refresh.

## Arm haptic and minimum turn

Aziz, 2026-12-04: "all swipe to refreshes should have some debouncing so that there's some haptic
involved. so that the user gets the feeling that something was attempted". Every pull to refresh in
the app now shares one `RefreshPacer` (CmuxMobileSupport):

- The refresh turns for at least `RefreshPacer.minimumVisible` (0.7 s) from the moment it starts, even
  when the reload answers at once. A slower reload is not made longer. A second pull while one runs
  starts no second load; it ends with the running one.
- The pull arms with one light impact. `ListPullToRefresh` plays it itself (prepared as the first tick
  shows, played on the frame the pull reaches 186 pt). `UIRefreshControl`, and SwiftUI's
  `.refreshable` that uses it, plays its own (iOS 27's UIKitCore: `_UIRefreshControlContentView`
  holds a `UIImpactFeedbackGenerator`), so those screens add none. No completion haptic: the system's
  control plays none. VoiceOver's three-finger scroll refreshes with no haptic.
- SwiftUI screens use `.cmuxRefreshable { … }` instead of `.refreshable`; the Feed's
  `UIRefreshControl` runs its read through a `RefreshPacer`.

`RefreshPacerTests` (CmuxMobileSupportTests) checks the pacing with a hand-moved clock.
`RefreshHapticUITests` pulls Workspaces, Agent Chats, the Feed and Settings > Devices in light and
dark and reads the DEBUG readout `refresh.ledger` (`CMUX_MOBILE_REFRESH_LEDGER=1`: refreshes begun and
ended, how long each turned, arm haptics, every `UIImpactFeedbackGenerator` impact), since a simulator
plays no haptics.

## Rig

The list rig (`verify/listperf/rig.sh`, `ListStressRig`) with two settings:

- `CMUX_MOBILE_LIST_REFRESH_SECONDS=S`: the mock Workspaces list gets a refresh lasting S seconds.
- `CMUX_MOBILE_LIST_PULL_TRACE=1` (with `CMUX_MOBILE_LIST_PASSES=0`): one `PULL` line per frame that
  changes (category `frames`): the list's offset and top inset, whether a finger holds it, the
  wheel's centre and height, and the search field's top and height, in window points.

```bash
HOST=aws-m4pro-2 DIR=ptr verify/listperf/rig.sh sync      # aws-m4pro-2 has the iOS 27 simulator and AXe
# build (Xcode 27.0 there; Xcode 26.6 needs a host with the iOS 26.5 runtime, such as aws-m4pro-6)
SIMCTL_CHILD_CMUX_MOBILE_LIST_SCREEN=workspaces SIMCTL_CHILD_CMUX_MOBILE_LIST_PASSES=0 \
SIMCTL_CHILD_CMUX_MOBILE_LIST_REFRESH_SECONDS=1.2 SIMCTL_CHILD_CMUX_MOBILE_LIST_PULL_TRACE=1 \
  xcrun simctl launch "$UDID" "$BUNDLE" -cmuxMobile.setupComplete YES -cmux-mobile-no-restore
axe swipe --start-x 220 --start-y 300 --end-x 220 --end-y 420 --duration 0.5 --udid "$UDID"   # reveal the field
axe swipe --start-x 220 --start-y 260 --end-x 220 --end-y 700 --duration 1.4 --udid "$UDID"   # pull to refresh
xcrun simctl spawn "$UDID" log show --last 1m --info --predicate 'category == "frames"' | grep PULL
```

Pass: `search=` never changes during a pull or a refresh, the wheel's centre is below the field
(field top + field height + 30 while refreshing), and the list's top inset (`inset=`) is the same
before, during and after the refresh. In the recording, no frame has anything but the ticks
around the wheel (crop the wheel's 40 pt and compare each frame with the last frame before the
refresh starts).

The regression tests are `WorkspacesPullToRefreshTests` (CmuxMobileWorkspacesTests). In a
navigation controller with an inline title and a collapsible search drawer, the list's refresh
UI is in the list and none of it is in the navigation bar. A refresh never changes the list's
inset or offset. The wheel stays at one place on screen while the rows spring back under it. Nothing draws behind
the wheel at the start of a pull, at the threshold, while it turns, while it shrinks away, after a
cancelled pull, or on a second pull. One held pull starts one refresh.
`HomePullToRefreshUITests` checks the same on Home's Chiefs list.
