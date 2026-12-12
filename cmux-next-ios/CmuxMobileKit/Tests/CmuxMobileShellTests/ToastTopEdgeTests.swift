#if os(iOS)
import CoreGraphics
@testable import CmuxMobileDesign
import Testing

/// The app's top toast starts under the screen's navigation bar and a page's top banner, never on
/// the bar's row (``ToastTopEdge``). Frames are window points on an iPhone 17 Pro: the toast's top
/// is the top safe area (62), the bar runs to 116.
@Suite struct ToastTopEdgeTests {
    let top: CGFloat = 62
    let bar = CGRect(x: 0, y: 62, width: 402, height: 54)

    @Test func noBarLeavesTheToastAtTheSafeArea() {
        #expect(close(ToastTopEdge.inset(top: top, bars: [], banners: []), 0))
    }

    @Test func theToastStartsUnderTheBar() {
        #expect(close(ToastTopEdge.inset(top: top, bars: [bar], banners: []), 54))
    }

    @Test func aBannerUnderTheBarPushesTheToastBelowIt() {
        let banner = CGRect(x: 120, y: 124, width: 160, height: 36)
        #expect(close(ToastTopEdge.inset(top: top, bars: [bar], banners: [banner]), 98)) // the banner's bottom, 160, less the top
    }

    @Test func aBannerFarDownThePageDoesNotMoveIt() {
        let lower = CGRect(x: 120, y: 400, width: 160, height: 36)
        #expect(close(ToastTopEdge.inset(top: top, bars: [bar], banners: [lower]), 54))
    }

    /// A sheet's bar starts lower: it is not the screen's bar.
    @Test func aSheetsBarDoesNotCount() {
        let sheetBar = CGRect(x: 0, y: 120, width: 402, height: 54)
        #expect(close(ToastTopEdge.inset(top: top, bars: [sheetBar], banners: []), 0))
    }

    /// A host already under the bar (a page's own toast) adds nothing.
    @Test func aHostUnderTheBarAddsNothing() {
        #expect(close(ToastTopEdge.inset(top: 116, bars: [bar], banners: []), 0))
    }

    /// Two stacked banners: the toast goes under both, in order.
    @Test func stackedBannersAreFollowedInOrder() {
        let second = CGRect(x: 100, y: 168, width: 200, height: 36)
        let first = CGRect(x: 120, y: 124, width: 160, height: 36)
        #expect(close(ToastTopEdge.inset(top: top, bars: [bar], banners: [second, first]), 142)) // the second banner's bottom, 204, less the top
    }

    private func close(_ inset: CGFloat, _ expected: CGFloat) -> Bool {
        abs(inset - expected) < 0.01
    }
}
#endif
