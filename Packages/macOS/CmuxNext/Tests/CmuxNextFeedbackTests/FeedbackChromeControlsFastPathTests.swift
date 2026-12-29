import AppKit
import CmuxNextDesign
@testable import CmuxNextFeedback
import Testing

@MainActor
@Suite struct FeedbackChromeControlsFastPathTests {
    @Test func hairlineCachesSeparatorColorAndUpdatesOnAppearanceFlip() {
        _ = NSApplication.shared
        let hairline = FeedbackHairlineView()
        hairline.appearance = NSAppearance(named: .aqua)
        hairline.applyColors()
        let aquaColor = hairline.appliedSeparatorColor
        #expect(aquaColor != nil)
        #expect(hairline.layer?.backgroundColor == aquaColor)

        hairline.applyColors()
        #expect(hairline.appliedSeparatorColor == aquaColor)

        hairline.appearance = NSAppearance(named: .darkAqua)
        hairline.applyColors()
        #expect(hairline.appliedSeparatorColor != nil)
        #expect(hairline.appliedSeparatorColor != aquaColor)
        #expect(hairline.layer?.backgroundColor == hairline.appliedSeparatorColor)
    }

    @Test func headerCloseButtonCachesPaintStateAcrossSteadyStateAndHighlight() {
        _ = NSApplication.shared
        let button = FeedbackHeaderCloseButton()
        button.appearance = NSAppearance(named: .aqua)
        button.applyColors()
        let restPaint = button.appliedPaintState
        #expect(restPaint != nil)

        button.applyColors()
        #expect(button.appliedPaintState == restPaint)

        button.isHighlighted = true
        #expect(button.appliedPaintState != restPaint)
    }

    @Test func attachButtonCachesPaintStateAndIntrinsicContentSize() {
        _ = NSApplication.shared
        let button = FeedbackAttachButton(title: "Attach files")
        button.appearance = NSAppearance(named: .aqua)
        button.applyColors()
        let aquaPaint = button.appliedPaintState
        #expect(aquaPaint != nil)

        let firstSize = button.intrinsicContentSize
        #expect(firstSize.width > 0)
        #expect(button.cachedIntrinsicSize?.size == firstSize)

        // Steady-state repeat calls retain paint state and cached intrinsic size.
        button.applyColors()
        #expect(button.appliedPaintState == aquaPaint)
        #expect(button.intrinsicContentSize == firstSize)

        // Disabling updates paint state; appearance flip refreshes colors.
        button.isEnabled = false
        let disabledPaint = button.appliedPaintState
        #expect(disabledPaint != aquaPaint)

        button.appearance = NSAppearance(named: .darkAqua)
        button.applyColors()
        #expect(button.appliedPaintState != disabledPaint)
    }
}
