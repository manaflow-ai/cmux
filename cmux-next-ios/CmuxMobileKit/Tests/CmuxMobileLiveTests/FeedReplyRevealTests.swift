@testable import CmuxMobileFeed
import Foundation
import Testing

/// Where the Feed rests while a reply field has the keyboard (`FeedReplyReveal`). The numbers are
/// Aziz's recording (2026-11-28, a 932 pt phone): bars down to 103 pt, the keyboard's top at 585 pt,
/// the list at offset 1000, so a field at screen y sits at content y + 1000.
@Suite struct FeedReplyRevealTests {
    static let offset: CGFloat = 1000
    static let visibleTop: CGFloat = offset + 103
    static let keyboardTop: CGFloat = offset + 585

    static func field(screenY: CGFloat, height: CGFloat = 40) -> CGRect {
        CGRect(x: 72, y: offset + screenY, width: 340, height: height)
    }

    static func rest(_ field: CGRect, maxOffset: CGFloat = 10_000) -> CGFloat {
        FeedReplyReveal.offset(field: field, offset: offset, visibleTop: visibleTop, keyboardTop: keyboardTop,
                               minOffset: -103, maxOffset: maxOffset)
    }

    @Test func aFieldAlreadyClearOfTheKeyboardMovesNothing() {
        // The recording's four taps, had nothing scrolled: 331-371, 346-386, 523-563, 418-458.
        for y: CGFloat in [331, 346, 523, 418] {
            #expect(Self.rest(Self.field(screenY: y)) == Self.offset)
        }
    }

    @Test func aCoveredFieldMovesOnlyAsFarAsItMust() {
        // The first tap as it ended: the field at 689-729 under a keyboard from 585.
        let field = Self.field(screenY: 689)
        let rested = Self.rest(field)
        #expect(rested == Self.offset + (729 - (585 - FeedReplyReveal.gap)))
        // On screen after the move: its bottom 12 pt above the keyboard.
        #expect(field.maxY - rested == 585 - FeedReplyReveal.gap)
    }

    @Test func aFieldWithinTheGapMovesByTheRest() {
        let field = Self.field(screenY: 535) // bottom at 575, 10 pt above the keyboard
        #expect(Self.rest(field) == Self.offset + 2)
    }

    @Test func aFieldUnderTheBarsComesDown() {
        let field = Self.field(screenY: 90)
        #expect(Self.rest(field) == Self.offset - (103 + FeedReplyReveal.gap - 90))
    }

    @Test func theListsEndLimitsTheMove() {
        // Near the end the list cannot go past its last offset (the keyboard's inset sets it).
        let field = Self.field(screenY: 740)
        #expect(Self.rest(field, maxOffset: Self.offset + 50) == Self.offset + 50)
    }

    @Test func aFieldTallerThanTheRoomKeepsItsTop() {
        let field = Self.field(screenY: 300, height: 500)
        // Up only until its top reaches the bars' edge plus the gap.
        #expect(Self.rest(field) == Self.offset + (300 - 103 - FeedReplyReveal.gap))
    }

    @Test func theKeyboardReplacesTheNewTaskRoom() {
        // No keyboard: the New Task button's room.
        #expect(FeedReplyReveal.bottomInset(keyboardUp: false, covered: 0, systemInset: 83, room: 68) == 68)
        // The keyboard over the list (347 pt of a 932 pt list over an 83 pt tab bar): what it covers beyond
        // the tab bar, and no room on top (the button is behind the keyboard).
        #expect(FeedReplyReveal.bottomInset(keyboardUp: true, covered: 347, systemInset: 83, room: 68) == 264)
        // A host that already gives the keyboard as safe area, or a list that ends at the keyboard: nothing more.
        #expect(FeedReplyReveal.bottomInset(keyboardUp: true, covered: 347, systemInset: 347, room: 68) == 0)
        #expect(FeedReplyReveal.bottomInset(keyboardUp: true, covered: 0, systemInset: 0, room: 68) == 0)
    }
}
