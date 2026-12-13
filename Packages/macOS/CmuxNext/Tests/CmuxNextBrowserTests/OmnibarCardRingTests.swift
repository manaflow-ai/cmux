import AppKit
@testable import CmuxNextBrowser
import Testing

/// Lucas 2026-12-05, at the open omnibar's top-left corner: "there is a pixel or something chipped there". The part of
/// the suggestion card around the bar (``SuggestionCardView/ring``) was one path: its frame with rounded top corners,
/// and the bar as an even-odd hole. With the card's sides on the bar's and a corner taller than the card's reach above
/// the bar, the hole's top corners lie outside the rounded ones, and an even-odd fill paints what is in one subpath
/// only: a dot at each top corner of the bar, outside the card's curve. The ring is now the card's own rounded shape,
/// and a mask takes the bar out of it.
@MainActor struct OmnibarCardRingTests {
    /// The card as the app places it under a tab strip: rows 164 high, the bar 30 high above them, the card 5 above the
    /// bar, its sides the bar's.
    static func panel() -> SuggestionCardView {
        let panel = SuggestionCardView(frame: NSRect(x: 0, y: 0, width: 400, height: 199))
        panel.cardFrame = NSRect(x: 0, y: 0, width: 400, height: 164)
        panel.ringFrame = NSRect(x: 0, y: 164, width: 400, height: 35)
        panel.ringHole = NSRect(x: 0, y: 164, width: 400, height: 30)
        panel.layout()
        return panel
    }

    @Test func theRingIsTheCardsTopWithTheBarCutOut() throws {
        let panel = Self.panel()
        let top = OmnibarCardTopView(frame: NSRect(x: 0, y: 0, width: 400, height: 35))
        top.layout()
        #expect(!panel.ring.isHidden && panel.ring.frame == panel.ringFrame)
        #expect(panel.ring.cornerRadius == top.card.cornerRadius && panel.ring.cornerCurve == top.card.cornerCurve
            && panel.ring.maskedCorners == top.card.maskedCorners, "the ring and the card top behind the bar draw two corners")
        #expect(panel.ring.mask === panel.ringCut)
        let shown = try #require(panel.ringCut.path)
        #expect(shown.contains(CGPoint(x: 200, y: 32.5), using: .evenOdd), "the band above the bar does not show")
        #expect(!shown.contains(CGPoint(x: 200, y: 15), using: .evenOdd), "the ring covers the bar")
    }

    /// The chip: inside the bar's frame, between the bar's square corner and the card's curve.
    @Test func theRingPaintsNothingAtTheBarsCorners() throws {
        try #require(OmnibarStyle.cardCornerRadius > 5, "setup: the card's corner is taller than its reach above the bar")
        let shown = try #require(Self.panel().ringCut.path)
        for x in [0.25, 0.75, 1.5, 398.5, 399.25, 399.75] as [CGFloat] {
            for y in [29.75, 29.25, 28, 26, 0.25] as [CGFloat] {
                #expect(!shown.contains(CGPoint(x: x, y: y), using: .evenOdd), "the ring paints at \(x), \(y), in the bar's frame")
            }
        }
    }

    @Test func aCardWithNoReachHasNoRing() {
        let panel = SuggestionCardView(frame: NSRect(x: 0, y: 0, width: 400, height: 164))
        panel.cardFrame = NSRect(x: 0, y: 0, width: 400, height: 164)
        panel.layout()
        #expect(panel.ring.isHidden)
    }
}
