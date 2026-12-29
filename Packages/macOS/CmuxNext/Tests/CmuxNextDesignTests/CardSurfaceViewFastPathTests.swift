import AppKit
import CmuxTheme
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Testing

@MainActor @Suite(.serialized) struct CardSurfaceViewFastPathTests {
    private static func scope(dark: Bool) throws -> ThemeScope {
        let scope = ThemeScope(level: .room)
        let input = dark
            ? ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
            : ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        scope.setOverride(try #require(ThemeSpec("Card FastPath \(dark ? "dark" : "light")")), input: input, animated: false)
        return scope
    }

    @Test func cachesPaintStateAcrossRepeatUpdatesAndRestoresLayerDrift() throws {
        let scope = try Self.scope(dark: false)
        let card = CardSurfaceView(reduceTransparency: ReduceTransparency(system: { false }, changes: NotificationCenter()))
        card.frame = NSRect(x: 0, y: 0, width: 216, height: 120)
        scope.root(card)

        card.updateLayer()
        let initial = try #require(card.appliedPaintState)
        let initialRim = try #require(card.rimView)
        let initialEdge = try #require(card.edgeView)
        #expect(initial.hasEdge)
        #expect(card.layer?.backgroundColor == initial.backgroundColor)
        #expect(initialEdge.layer?.borderColor == initial.edgeBorderColor)
        #expect(initialEdge.layer?.borderWidth == initial.edgeBorderWidth)

        // Repeat display pass keeps state and subview identities intact.
        card.updateLayer()
        #expect(card.appliedPaintState == initial)
        #expect(card.rimView === initialRim)
        #expect(card.edgeView === initialEdge)

        // Live layer verification restores external drift on the next updateLayer().
        card.layer?.backgroundColor = nil
        initialEdge.layer?.borderWidth = 0
        card.updateLayer()
        #expect(card.layer?.backgroundColor == initial.backgroundColor)
        #expect(initialEdge.layer?.borderWidth == initial.edgeBorderWidth)
    }

    @Test func updatesPaintStateAcrossTintReduceTransparencyAndCornerRadiusChanges() throws {
        let scope = try Self.scope(dark: false)
        var reduced = false
        let card = CardSurfaceView(reduceTransparency: ReduceTransparency(system: { reduced }, changes: NotificationCenter()))
        card.frame = NSRect(x: 0, y: 0, width: 216, height: 120)
        scope.root(card)

        card.updateLayer()
        let tinted = try #require(card.appliedPaintState)
        #expect(tinted.hasEdge)

        card.cornerRadius = 14
        #expect(card.layer?.cornerRadius == 14)
        #expect(card.edgeView?.layer?.cornerRadius == 14)
        card.cornerRadius = 14
        #expect(card.layer?.cornerRadius == 14)

        card.takesThemeTint = false
        card.updateLayer()
        let neutral = try #require(card.appliedPaintState)
        #expect(neutral.hasEdge)
        #expect(card.layer?.backgroundColor == neutral.backgroundColor)

        reduced = true
        card.updateLayer()
        let opaque = try #require(card.appliedPaintState)
        #expect(!opaque.hasEdge)
        #expect(card.rimView == nil)
        #expect(card.edgeView == nil)
        #expect(card.layer?.borderWidth == Metrics.lineWidth(1))

        reduced = false
        card.updateLayer()
        let restored = try #require(card.appliedPaintState)
        #expect(restored.hasEdge)
        #expect(card.rimView != nil)
        #expect(card.edgeView?.layer?.borderWidth == Metrics.lineWidth(0.5))
    }
}
