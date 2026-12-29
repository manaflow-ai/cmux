import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextDesign
import Testing

@MainActor @Suite struct FocusModeAndCloudEgressFastPathTests {
    @Test func focusModeBadgeCachesPaintStateAndRestoresLayerDrift() throws {
        let badge = FocusModeBadgeView(frame: .zero)
        let first = try #require(badge.appliedPaintState)
        #expect(badge.layer?.backgroundColor == first.backgroundColor)

        badge.updateLayer()
        #expect(badge.appliedPaintState == first)

        badge.layer?.backgroundColor = nil
        badge.updateLayer()
        #expect(badge.layer?.backgroundColor == first.backgroundColor)
    }

    @Test func cloudEgressButtonCachesGlyphPaintAndLayoutAcrossRepeats() throws {
        let button = CloudEgressButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        let cloud = BrowserEgressSwitch(choice: .automatic, leavesFromCloud: true, machineName: "Cloud-1")
        let local = BrowserEgressSwitch(choice: .local, leavesFromCloud: false, machineName: "Cloud-1")

        button.show(cloud)
        let cloudKey = try #require(button.appliedGlyphKey)
        #expect(cloudKey.icon == .cloud)

        button.layout()
        let expectedRadius = OmnibarStyle.starPlateCornerRadius(side: 24)
        #expect(button.layer?.cornerRadius == expectedRadius)

        button.updateLayer()
        let firstTint = try #require(button.appliedTintState)
        let firstFill = try #require(button.appliedFillState)
        #expect(firstFill.fillColor == nil)

        // Repeat layout and display pass keep cached keys stable.
        button.layout()
        button.updateLayer()
        #expect(button.appliedTintState == firstTint)
        #expect(button.appliedFillState == firstFill)

        // Live layer drift is repaired on updateLayer().
        button.layer?.backgroundColor = NSColor.systemRed.cgColor
        button.updateLayer()
        #expect(button.layer?.backgroundColor == nil)

        // Switching egress state updates appliedGlyphKey and reuses cached glyph when switching back.
        button.show(local)
        let localKey = try #require(button.appliedGlyphKey)
        #expect(localKey.icon == .machineLocal)
        button.show(cloud)
        #expect(button.appliedGlyphKey == cloudKey)
    }
}
