# Native 120 Hz: tracking areas and main-thread hot frames (cmux NEXT, macOS)

**Evidence date:** 2026-12-15
**Scope:** the AppKit side of cmux NEXT at 120 Hz: scrolling in the sidebar, vertical tab list and a long agent chat; a live window resize, with and without a toast; a pane-divider drag.
**Ask:** Leo, 2026-12-15: "i also just really want us at 120hz!!!"

## How it was measured

The `native-120` suite of `scripts/measure/split-spring.sh` (`scripts/cmux-next/native-120-bench.py`, #84307) runs a DEV build on a fleet Mac with a 120 Hz virtual display, 3 rounds per phase.

- **Frames:** display-link intervals from `debug.frames`. Each table gives p50/p95 and the number of intervals (n), plus frames over 8.33 ms as p50/p95 across rounds.
- **Tracking areas:** per-class `updateTrackingAreas`, `addTrackingArea` and `removeTrackingArea` calls, counted by `debug.layout_counters {"tracking_areas": "start"}`. The counting swaps the methods in only while a measurement asks for it, so it costs nothing otherwise.
- **Main thread:** macOS `sample` of the main thread during each phase. Shares are inclusive and computed over busy samples only, with idle `mach_msg` waits left out.

Each table below comes from one Mac (r1: harness `bc8c1a5e`). The Macs differ a lot: a live window resize had p95 intervals of 59-85 ms on the r1 Mac and 8.33 ms on two others. So every before/after here pairs runs from a single Mac.

## Result 1: scrolling makes no tracking-area calls

| phase (r1, 3 rounds) | frames over 8.33 ms p50 / p95 | interval p50 / p95 ms (n) | main p95 ms | `updateTrackingAreas` | add + remove |
|---|---|---|---|---|---|
| scroll, sidebar | 5 / 10 | 8.33 / 8.33 (1665) | 2.33 | 0 | 0 |
| scroll, vertical tabs | 1 / 4 | 8.33 / 8.33 (1647) | 1.49 | 0 | 0 |
| scroll, agent chat | 2 / 2 | 8.33 / 8.33 (1678) | 2.38 | 0 | 0 |
| live window resize | 65 / 66 | 8.33 / 59.21 (595) | 62.08 | 2110 | 42 |
| live window resize, toast shown | 51 / 54 | 8.33 / 85.02 (571) | 85.05 | 2124 | 42 |
| divider drag | 11 / 21 | 8.33 / 8.33 (1086) | 8.28 | 690 | 3 |

Per class, all phases and rounds (`updateTrackingAreas` / add / remove):

| class | r1 |
|---|---|
| `HoverRevealProbe` | 4924 / 0 / 0 |
| `NSThemeFrame` (AppKit) | 0 / 24 / 24 |
| `_NSThemeZoomWidget` (AppKit) | 0 / 12 / 12 |
| `SidebarScrollView` | 0 / 6 / 6 |
| `StatusIndicatorView` | 0 / 0 / 3 |

None of the views flagged by the doctor rule `swift-tracking-area-invisiblerect` was called in these gestures. Their conversions (#84314, merged e8c5c1f9; #84406, #84409, #84415) are correct to make, since a view resized with them on screen rebuilt its areas and AppKit's tool-tip areas were dropped. They do not move these frame numbers.

## Result 2: the main thread during scroll

During scroll the main thread is mostly idle: 210 busy samples of 4569 in the chat scroll, 180 of 4963 in the tab list.

The largest app-owned cost was `ControlSnapshotPublisher.publishNow`, at 19.5% of busy samples (chat) and 13.9% (tab list). The bench polls `perf.drive.scroll` every 100 ms. Each poll, a main-actor method, marked the control snapshot stale, and the next request's `ControlSnapshotStore.fresh()` mapped the whole topology (`ControlTopologyMapper.workspaces`, `applyAppFacts`, `ControlTabTitleCache.titles`). #84755 makes the `perf.*` probes leave the snapshot fresh, as `debug.mouse` already does.

The same frame on a second fleet Mac (r3) was 3.3% (chat) and 4.0% (tab list) of busy samples. Its cost grows with the number of workspaces the host's daemon holds. On that Mac the top frames during scroll were:

- the display-link callback driving the synthetic scroll (the bench's own driver): 33-36%;
- `ShellWindow.sendEvent`: 8-15%;
- `CEFMessagePump.timerFired`: 12% (chat);
- `MainThreadWatchdog.heartbeat`: 6-7%;
- `ScrollFrameSignpost.begin`: 4%.

There were 0 frames over 8.33 ms in any scroll phase on that Mac.

Before/after for #84755 on one Mac: added when the pinned runs finish.

## Result 3: resize is where frames drop

On the r1 Mac, live resize is the phase far from 120 Hz (p95 interval 59-85 ms). Its main-thread profile before #84595:

- `CmuxToastOverlayHost` reanchor and settle: 317 of about 1100 busy samples when a toast is shown. #84595 drops the slide during a live resize and the re-tell when nothing moved.
- `LayoutRootView.fitScreensToBounds` → `ScreenContentView.setFrameSize` → `reconcileAndScroll` → `layoutSubtreeIfNeeded` (`PaneContentView.layout`, the CEF page view resize): about 190.
- `SidebarView.layout`: 129. `SidebarRailView.relayout`: 100.
- `HoverRevealProbe.updateTrackingAreas`: about 700 calls per resize round. It is cheap per call, but it runs on every geometry change.

## Open

- Palette and popup phases: the driver looked for windows in `NSApp.orderedWindows`, which leaves out panels; the fix is in a follow-up to #84307.
- Resize: the layout chain above (pane content and CEF resize, sidebar layout) is the next Step-3 target.
