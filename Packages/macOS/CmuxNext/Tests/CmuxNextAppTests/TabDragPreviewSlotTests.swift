import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// A tab dragged over another pane's tab bar previews where it lands: in a gap as wide as that bar's tabs, its ghost
/// drawn in that gap as a tab of that width. The ghost's picture used to be scaled into the gap, squeezed in a crowded
/// bar; then the gap kept the dragged tab's own width, which hid the narrower tabs it passed and left the bar a second
/// layout for the drop. Now the gap is one of the bar's tabs and the ghost is drawn again for the width it shows at
/// (`TabDragIsATabOfItsStripTests`). And over a bar at the top of a screen the ghost hung below the bar.
@MainActor @Suite(.serialized, .closesItsWindows,
                 .enabled(if: !NSScreen.screens.isEmpty || ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1",
                          "the drag tests need a display"))
struct TabDragPreviewSlotTests {
    /// A bar of `count` tabs in a 1200-point window: with many, each tab is narrower than its full width.
    private static func crowded(_ count: Int) throws -> (PaneCloseControllerTests.Shown, TabStripView) {
        let tabs = (1...count).map { TabSnapshot(surface: SurfaceID(rawValue: UInt64($0)), title: "Tab \($0)") }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: tabs)])
        let shown = try PaneCloseControllerTests.Shown(tree: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen]),
        ]))
        let strip = try shown.controller(1).view.stripView
        strip.syncFromModel()
        return (shown, strip)
    }

    @Test func aDraggedTabOpensAGapAsWideAsTheBarsTabsInACrowdedBar() throws {
        let (shown, strip) = try Self.crowded(24)
        defer { shown.end() }
        let point = shown.window.convertPoint(toScreen: strip.convert(CGPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil))
        let width: CGFloat = 180
        let gap = try #require(strip.dropHitTest(screenPoint: point, payload: .tab(id: "incoming", sourceStripID: UUID(), width: width))?.ghostFrame)
        try #require(gap.width < width - 1, "SETUP: the bar is not crowded: its gap is \(gap.width) wide, the dragged tab \(width)")
        let laidOut = try #require(strip.result.slot(TabStripView.placeholderID), "the bar shows no gap")
        #expect(abs(laidOut.width - gap.width) <= 0.5, "the bar lays its gap out \(laidOut.width) wide and proposes \(gap.width)")
        let tabs = strip.result.slots.filter { $0.isFlexible && $0.id != TabStripView.placeholderID }
        let beside = try #require(tabs.first, "SETUP: the bar has no tab")
        #expect(abs(laidOut.width - beside.width) <= 1, "the gap is \(laidOut.width) wide, the bar's tabs \(beside.width)")
        strip.dropExited()
        #expect(strip.result.slot(TabStripView.placeholderID) == nil, "the gap outlived the drag")
    }

    /// The ghost's panel stays where it is put when its shadow room reaches above the screen's visible area (a tab bar
    /// at the top of a screen, under the menu bar): AppKit's constraint moved it down, off the gap.
    @Test func theGhostKeepsItsPlaceUnderTheMenuBar() throws {
        let screen = try #require(NSScreen.main)
        let ghost = TabDragGhostPanel(tabImage: nil, tabSize: CGSize(width: 180, height: 30), grabOffset: .zero, aspect: nil, scale: 2,
                                      onGlass: false)
        defer { ghost.panel.orderOut(nil); ghost.panel.close() }
        ghost.panel.orderFrontRegardless()
        let size = ghost.panel.frame.size
        let origin = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY - size.height + 24)
        ghost.panel.setFrameOrigin(origin)
        #expect(ghost.panel.frame.origin == origin, "the ghost moved from \(origin) to \(ghost.panel.frame.origin)")
        let above = NSRect(origin: origin, size: size)
        #expect(ghost.panel.constrainFrameRect(above, to: screen) == above)
    }
}
