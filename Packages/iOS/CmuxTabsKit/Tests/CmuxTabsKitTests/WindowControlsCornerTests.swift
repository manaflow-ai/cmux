#if os(iOS)
@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// The iPad window controls (close, minimize, arrange) sit in the top-leading corner of an
/// iPhone app's window. On an iPad Air 11-inch (M3) with iPadOS 27.2 they covered the top
/// bar's Back, and a tap on Back opened them instead of leaving the terminal (App Review
/// device, 2026-12-05). The top row now starts past that corner, as a navigation bar's
/// leading items do; on iPhone the corner is empty and nothing moves.
@MainActor
struct WindowControlsCornerTests {
    /// The iPhone-sized window on iPad: 410 x 1180, a 24 pt status bar.
    private let size = CGSize(width: 410, height: 1180)
    private let safeTop: CGFloat = 24
    private let safeBottom: CGFloat = 20
    /// A corner like the window controls': wider than the side inset, reaching below the bar's top.
    private let corner = CGSize(width: 62, height: 60)

    private var metrics: TabsKitTheme.Metrics {
        var m = TabsKitTheme.Metrics()
        m.barEdge = .top
        return m
    }

    private func layout(corner: CGSize, editing: Bool = false, noBack: Bool = false) -> ToolbarLayout {
        ToolbarLayout.make(metrics: metrics, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0,
                           bar: .expanded, editing: editing, splitBack: false, labelWidth: 69, noBack: noBack,
                           leadingCorner: corner)
    }

    /// No corner (iPhone): the top row is where it always was.
    @Test func anEmptyCornerMovesNothing() {
        let plain = layout(corner: .zero)
        #expect(plain.back.minX == metrics.topSideInset)
        #expect(plain == layout(corner: CGSize(width: 0, height: 60)))
    }

    /// Back, the strip and the editing field start past the corner; Tabs keeps its place.
    @Test func backStartsPastTheWindowControls() {
        let plain = layout(corner: .zero)
        let cornered = layout(corner: corner)
        #expect(cornered.back.minX == metrics.topSideInset + corner.width)
        #expect(cornered.back.minX >= corner.width)
        #expect(cornered.back.minY == plain.back.minY)
        #expect(cornered.right == plain.right)
        #expect(cornered.stripFrame(metrics: metrics).minX > corner.width)
        #expect(layout(corner: corner, editing: true).capsule.minX == metrics.topSideInset + corner.width)
        #expect(layout(corner: corner, noBack: true).capsule.minX == metrics.topSideInset + corner.width)
    }

    /// A corner that ends above the row (controls in the status bar) leaves the row alone.
    @Test func aCornerAboveTheRowMovesNothing() {
        let barY = ToolbarLayout.topBarY(metrics: metrics, safeTop: safeTop)
        let shallow = CGSize(width: corner.width, height: barY)
        #expect(layout(corner: shallow) == layout(corner: .zero))
    }

    /// The grid's Back and Select's Close use the same rule, so Back stays in one place on page and grid.
    @Test func gridAndPageShareTheRule() {
        let barY = ToolbarLayout.topBarY(metrics: metrics, safeTop: safeTop)
        #expect(metrics.topLeading(rowY: barY, corner: corner) == layout(corner: corner).back.minX)
        #expect(metrics.topLeading(rowY: barY, corner: .zero) == metrics.topSideInset)
    }

    /// iPhone Duo's inner display reports its rounded screen corner, 55 x 55 pt, which reaches the
    /// top row (the status bar is in the display's side strip, so the row is high). UIKit's corner
    /// adaptation clears it with 16 pt, less than the row's 20 pt side inset: the row stays where it
    /// is on iPhone (it started 75 pt in, a gap no system bar has there). iPad's window controls take
    /// 66 pt (an iPad Air 11-inch in Windowed Apps), more than the side inset, so the row still
    /// starts past them.
    @Test func onlyACornerTheSideInsetDoesNotClearMovesTheRow() {
        let duo = CGSize(width: 55, height: 55)
        #expect(metrics.cornerToClear(duo, room: 16) == .zero)
        #expect(layout(corner: metrics.cornerToClear(duo, room: 16)) == layout(corner: .zero))
        #expect(metrics.cornerToClear(duo, room: metrics.topSideInset) == .zero)
        #expect(metrics.cornerToClear(corner, room: 66) == corner)
        #expect(layout(corner: metrics.cornerToClear(corner, room: 66)).back.minX == metrics.topSideInset + corner.width)
        // Before UIKit has been read, nothing moves.
        #expect(metrics.cornerToClear(corner, room: nil) == .zero)
        // The Teams drawer's title uses the same rule with its own side margin.
        #expect(LeadingCornerRoom.cornerToClear(duo, room: 16, sideInset: 20) == .zero)
        #expect(LeadingCornerRoom.cornerToClear(corner, room: 66, sideInset: 20) == corner)
    }

    /// The ‹ › dock under the bar lines up with the moved Back.
    @Test func dockFollowsBack() {
        var m = metrics
        m.controlsEdge = .top
        let bar = ToolbarLayout.make(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0,
                                     bar: .expanded, editing: false, splitBack: false, labelWidth: 69,
                                     leadingCorner: CGSize(width: corner.width, height: 200))
        let dock = ToolbarLayout.dock(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0,
                                      leadingCorner: CGSize(width: corner.width, height: 200))
        #expect(dock.minX == bar.back.minX)
    }
}
#endif
