import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingButtonFastPathTests {
    @Test func onboardingButtonCachesScalePaintStateAndLayoutKey() throws {
        let button = HomeChiefOnboardingButton(style: .segment, title: "Balanced")
        #expect(button.appliedScale == 1)

        let ink = HomeChiefOnboardingButton.Ink(
            text: NSColor.labelColor,
            hoverText: NSColor.controlAccentColor,
            fill: NSColor.clear,
            hoverFill: NSColor.quaternaryLabelColor,
            pressedFill: NSColor.tertiaryLabelColor,
            border: NSColor.separatorColor
        )
        button.applyInk(ink)
        let offPaint = try #require(button.appliedPaintState)
        #expect(!offPaint.isSegmentOn)

        // Repeat applyInk with identical resolved colors preserves appliedPaintState.
        button.applyInk(ink)
        #expect(button.appliedPaintState == offPaint)

        // Layout populates cachedLayoutKey and cachedLabelHeight and reuses them on identical passes.
        button.frame = NSRect(x: 0, y: 0, width: button.fittingWidth, height: button.height)
        button.layoutSubtreeIfNeeded()
        let firstLayout = try #require(button.cachedLayoutKey)
        let firstHeight = try #require(button.cachedLabelHeight)
        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        #expect(button.cachedLayoutKey == firstLayout)
        #expect(button.cachedLabelHeight?.height == firstHeight.height)

        // Repeating the same scale is a no-op (keeps cachedLayoutKey); changing scale invalidates it.
        button.applyScale(1)
        #expect(button.cachedLayoutKey == firstLayout)
        button.applyScale(1.25)
        #expect(button.appliedScale == 1.25)
        #expect(button.cachedLayoutKey == nil)

        // Picking the segment updates PaintState and LayoutKey.
        button.applySegmentOn(fill: NSColor.windowBackgroundColor, text: NSColor.labelColor)
        button.isOn = true
        let onPaint = try #require(button.appliedPaintState)
        #expect(onPaint.isSegmentOn)
        #expect(onPaint != offPaint)
        button.layoutSubtreeIfNeeded()
        #expect(button.cachedLayoutKey?.isSegmentOn == true)
    }
}
