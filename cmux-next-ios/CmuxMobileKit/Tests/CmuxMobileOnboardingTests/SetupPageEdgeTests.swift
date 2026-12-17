#if os(iOS)
import Foundation
@testable import CmuxMobileOnboarding
import Testing

/// A setup page's actions ride a bar over the scroll view (`safeAreaBar`), so the content's least
/// height is the scroll view's less the bar: short content centers in the visible part, and content
/// a few points taller scrolls under the bar's soft edge instead of losing a line under a hard one.
@Suite struct SetupPageEdgeTests {
    @Test func shortContentCentersAboveTheActions() {
        // iPhone 17 Pro, setup page: the scroll view runs to the bottom safe area, the bar is 130 pt.
        #expect(setupContentMinHeight(viewport: 740, actions: 130) == 610)
    }

    @Test func neverNegative() {
        #expect(setupContentMinHeight(viewport: 0, actions: 130) == 0)
        #expect(setupContentMinHeight(viewport: 100, actions: 130) == 0)
    }

    /// The page keeps its actions in the bar: a ScrollView row above a separate actions row is what
    /// cut the German Connect your Mac detail under a hard edge.
    @Test func actionsRideTheScrollViewsBottomBar() throws {
        let source = try String(contentsOf: setupSource(), encoding: .utf8)
        let page = try #require(source.range(of: "struct SetupPage<")).upperBound
        let body = String(source[page...].prefix(4000))
        #expect(body.contains(".safeAreaBar(edge: .bottom"))
        #expect(body.contains(".scrollEdgeEffectStyle(.soft, for: .bottom)"))
    }

    private func setupSource() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileOnboarding/Setup.swift")
    }
}
#endif
