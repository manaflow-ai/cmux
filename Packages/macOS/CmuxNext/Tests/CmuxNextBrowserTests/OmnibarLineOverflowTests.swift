import CoreGraphics
@testable import CmuxNextBrowser
import Testing

/// The fade and the caret's room of an address longer than its field while it edits (`OmnibarLineOverflow`; Lucas
/// 2026-12-05). A field's text box from 0 to 215 pt, in a clip from -3 to 217 pt, with a 20 pt fade.
@Suite struct OmnibarLineOverflowTests {
    private func line(start: CGFloat, width: CGFloat = 240.75, fade: CGFloat = 20) -> OmnibarLineOverflow {
        OmnibarLineOverflow(box: 0...215, lineStart: start, ink: (start + 2)...(start + 2 + width), fade: fade)
    }

    private func stops(_ line: OmnibarLineOverflow) -> [OmnibarLineOverflow.Stop]? {
        // Locations back in points of the field.
        line.fadeStops(clipMinX: -3, clipWidth: 220)?.map { .init(location: ($0.location * 220 - 3).rounded(), alpha: $0.alpha) }
    }

    @Test func aLineThatFitsHasNoFade() {
        let short = line(start: 0, width: 100)
        #expect(short.hiddenLeading == 0 && short.hiddenTrailing == 0)
        #expect(short.fadeStops(clipMinX: -3, clipWidth: 220) == nil)
    }

    /// Shown from its start, as focus leaves it: the end fades over the whole fade width and nothing shows past the
    /// box, as the resting address; the start shows whole, the clip's margin too.
    @Test func aLineShownFromItsStartFadesAtItsEndAlone() {
        let home = line(start: 0)
        #expect(home.scrolled == 0 && home.hiddenLeading == 0 && home.hiddenTrailing == 27.75)
        #expect(stops(home) == [.init(location: -3, alpha: 1), .init(location: 0, alpha: 1), .init(location: 0, alpha: 1),
                                .init(location: 195, alpha: 1), .init(location: 215, alpha: 0), .init(location: 217, alpha: 0)])
    }

    /// A line a little longer than the field, shown from its start, fades over the whole width too: the resting
    /// address does, and focus moves no pixel of it.
    @Test func aLineShownFromItsStartFadesAsTheRestingLine() throws {
        let home = line(start: 0, width: 218)
        #expect(home.hiddenTrailing == 5 && home.scrolled == 0)
        #expect(try #require(stops(home))[3] == .init(location: 195, alpha: 1))
    }

    /// A box narrower than its two fades shares itself between them: the stops stay in order.
    @Test func aNarrowBoxSharesItselfBetweenTheFades() throws {
        let narrow = OmnibarLineOverflow(box: 0...30, lineStart: -100, ink: -98...200, fade: 20)
        let found = try #require(narrow.fadeStops(clipMinX: 0, clipWidth: 30))
        #expect(found.map(\.location) == [0, 0, 0.5, 0.5, 1, 1] && found.map(\.alpha) == [0, 0, 1, 1, 0, 0])
        #expect(narrow.shift(clearing: 29, scale: 2) == 14, "the caret keeps to the box's middle")
    }

    /// Scrolled to its end: the start fades, and the end shows to the clip's edge, where the caret after the last
    /// letter stands.
    @Test func aLineScrolledToItsEndFadesAtItsStartAlone() {
        let end = line(start: -28)
        #expect(end.hiddenTrailing == 0 && end.hiddenLeading == 26 && end.scrolled == 28)
        #expect(stops(end) == [.init(location: -3, alpha: 0), .init(location: 0, alpha: 0), .init(location: 20, alpha: 1),
                               .init(location: 215, alpha: 1), .init(location: 215, alpha: 1), .init(location: 217, alpha: 1)])
    }

    /// A fade is no wider than what it hides: it closes as the line's end comes into the box.
    @Test func aFadeIsNoWiderThanWhatItHides() throws {
        let middle = line(start: -8)
        #expect(middle.hiddenLeading == 6 && middle.hiddenTrailing == 19.75)
        let found = try #require(stops(middle))
        #expect(found[2] == .init(location: 6, alpha: 1) && found[3] == .init(location: 195, alpha: 1))
    }

    @Test func noFadeWidthMeansNoFadeAndNoShift() {
        let plain = line(start: -8, fade: 0)
        #expect(plain.fadeStops(clipMinX: -3, clipWidth: 220) == nil)
        #expect(plain.shift(clearing: 214, scale: 2) == 0)
    }

    /// A caret inside a fading end moves the line until it stands clear of the fade, in whole pixels.
    @Test func aCaretInAFadingEndMovesTheLine() {
        let home = line(start: 0)
        #expect(home.shift(clearing: 150, scale: 2) == 0, "a caret clear of the fade moved the line")
        #expect(home.shift(clearing: 200.3, scale: 2) == 5.5, "195 is the fade's start: 5.3 pt, up to a whole pixel")
        let end = line(start: -28)
        #expect(end.shift(clearing: 12, scale: 2) == -8)
        #expect(end.shift(clearing: 214.75, scale: 2) == 0, "the caret after the last letter is at no fade")
    }

    /// The line never moves past its end (the hidden ink comes whole into the box, no further) or its start.
    @Test func theLineStopsAtItsEnds() {
        let nearEnd = line(start: -24) // 3.75 pt of ink still hidden
        #expect(nearEnd.hiddenTrailing == 3.75)
        #expect(nearEnd.shift(clearing: 214, scale: 2) == 4, "3.75 pt, up to a whole pixel: the ink's end comes whole into the box")
        let nearStart = line(start: -5) // 3 pt of ink hidden, 5 pt from the start
        #expect(nearStart.shift(clearing: 4, scale: 2) == -5, "the line stops at its start")
    }
}
