#if os(iOS)
@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// The paged strip centers its active chip in the space between Back and Tabs. On iPad, window
/// controls can move Back inward, so the strip midpoint differs from the window's safe-band midpoint.
@MainActor
struct StripFrameTests {
    private let size = CGSize(width: 410, height: 1180)
    private let safeTop: CGFloat = 24
    private let safeBottom: CGFloat = 20
    private let windowControls = CGSize(width: 62, height: 60)

    private var metrics: TabsKitTheme.Metrics {
        var m = TabsKitTheme.Metrics()
        m.barEdge = .top
        return m
    }

    @Test func stripSharesTheHostRowBelowTheIPadTabBar() {
        // The iPad detail starts at y 96, with the 54-point navigation bar at y 106.
        let bar = CGRect(x: 0, y: 106 - 96, width: size.width, height: 54)
        let center = WindowTopInsetProbe.iPadInlineCenter(in: bar)
        #expect(center == 32)
        #expect(WindowTopInsetProbe.iPadInlineCenter(in: CGRect(x: 0, y: 0, width: 400, height: 44)) == 22)
        #expect(WindowTopInsetProbe.iPadInlineCenter(in: CGRect(x: 0, y: 4, width: 400, height: 32)) == 20)
        var m = metrics
        m.hostBar = true
        let inset = center - m.control / 2 - m.topBarGap
        #expect(ToolbarLayout.topBarY(metrics: m, safeTop: inset) == 20 + m.topBarGap)
        m.minimumTopInset = 0
        #expect(ToolbarLayout.topBarY(metrics: m, safeTop: inset) + m.control / 2 == 32)
    }

    /// A pushed workspace's first layout already has the iPhone's status bar inset for the host bar's
    /// row: the page's top inset never starts under the navigation bar and moves up 54 pt mid push
    /// (the new-chat prompt slid down 27 pt and snapped back, Aziz 2026-12-15). iPad still measures
    /// the bar's frame first.
    @Test func hostBarRowStartsAtTheStatusBarInsetOnIPhone() {
        #expect(WindowTopInsetProbe.seed(idiom: .phone, windowSafeTop: 62) == 62)
        #expect(WindowTopInsetProbe.seed(idiom: .pad, windowSafeTop: 24) == nil)
        #expect(WindowTopInsetProbe.seed(idiom: .phone, windowSafeTop: nil) == nil)
        #expect(WindowTopInsetProbe.seed(idiom: .phone, windowSafeTop: 0) == nil)
        // The page's top from that seed is the settled one, not the safe area's top under the bar.
        var m = metrics
        m.hostBar = true
        let navBarBottom: CGFloat = 116
        let seeded = WindowTopInsetProbe.seed(idiom: .phone, windowSafeTop: 62).map { min($0, navBarBottom) } ?? navBarBottom
        #expect(ToolbarLayout.barInset(metrics: m, size: CGSize(width: 402, height: 874), safeTop: seeded, safeBottom: 34)
                == ToolbarLayout.barInset(metrics: m, size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34))
    }

    @Test func stripCenterUsesItsActualFrameMidpoint() {
        let layout = ToolbarLayout.make(metrics: metrics, size: size, safeTop: safeTop, safeBottom: safeBottom,
                                        keyboard: 0, bar: .expanded, editing: false, splitBack: false,
                                        labelWidth: 69, leadingCorner: windowControls)
        let frame = layout.stripFrame(metrics: metrics)

        let center = size.width / 2
        #expect(frame.midX > center)
        #expect(layout.stripCenterX(idiom: .pad, bandCenter: center) == frame.midX)
        #expect(layout.stripCenterX(idiom: .phone, bandCenter: center) == center)
    }
}
#endif
