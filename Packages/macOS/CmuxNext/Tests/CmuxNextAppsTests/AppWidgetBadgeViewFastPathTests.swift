import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppWidgetBadgeViewFastPathTests {
    @Test func cachesLayoutAndPaintStateAndRestoresSublayerDrift() throws {
        let badge = AppWidgetBadgeView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        badge.layout()
        let disc = try #require(badge.layer?.sublayers?.first)
        let bar = try #require(badge.layer?.sublayers?.last)
        #expect(badge.lastLayoutBounds == badge.bounds)
        #expect(disc.frame == badge.bounds)
        #expect(disc.cornerRadius == 9)

        badge.updateLayer()
        let resting = try #require(badge.appliedPaintState)
        #expect(disc.backgroundColor == resting.discBackgroundColor)
        #expect(disc.borderColor == resting.discBorderColor)
        #expect(bar.backgroundColor == resting.barBackgroundColor)

        // Repeat layout and updateLayer keep cached states intact.
        badge.layout()
        badge.updateLayer()
        #expect(badge.lastLayoutBounds == badge.bounds)
        #expect(badge.appliedPaintState == resting)

        // External sublayer drift is repaired on next layout/updateLayer pass.
        disc.frame = .zero
        badge.layout()
        #expect(disc.frame == badge.bounds)

        disc.backgroundColor = nil
        bar.backgroundColor = nil
        badge.updateLayer()
        #expect(disc.backgroundColor == resting.discBackgroundColor)
        #expect(bar.backgroundColor == resting.barBackgroundColor)

        // Resizing updates layout bounds and sublayer geometry.
        badge.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        badge.layout()
        #expect(badge.lastLayoutBounds == badge.bounds)
        #expect(disc.frame == badge.bounds)
        #expect(disc.cornerRadius == 12)
    }
}
