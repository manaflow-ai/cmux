#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

/// The composer's field is glass whenever messages are behind it. On iOS 26
/// over dark it drew its own surface at all times, and a reader up in
/// history saw an opaque box over the messages under it.
@Suite struct ConversationComposerBackingTests {
    @Test func atRestOnTheNewestMessageNothingIsBehindTheField() {
        // The newest bubble ends a few points above the field (732.8 against 738.7 on a 17 Pro).
        #expect(!ConversationComposerBacking.messagesAreBehindField(contentBottom: 732.83, fieldTop: 738.67))
    }

    @Test func aReaderUpInHistoryHasMessagesBehindIt() {
        // Scrolled 300 pt up: the content runs on under the field and the keyboard.
        #expect(ConversationComposerBacking.messagesAreBehindField(contentBottom: 1032.83, fieldTop: 738.67))
    }

    @Test func aTranscriptShorterThanTheScreenIsNotBehindIt() {
        #expect(!ConversationComposerBacking.messagesAreBehindField(contentBottom: 180, fieldTop: 738.67))
    }

    @Test func contentThatTouchesTheFieldsEdgeIsNotBehindIt() {
        #expect(!ConversationComposerBacking.messagesAreBehindField(contentBottom: 738.67, fieldTop: 738.67))
        #expect(!ConversationComposerBacking.messagesAreBehindField(contentBottom: 739.1, fieldTop: 738.67))
        #expect(ConversationComposerBacking.messagesAreBehindField(contentBottom: 739.4, fieldTop: 738.67))
    }

    // MARK: Which surface

    /// The field drew its own surface at every height over the plain background, and its even rim
    /// became the glass's own (lit at two corners) as soon as a message came behind it: a reader a
    /// few points up saw the stroke change (a phone on iOS 26, 2026-12-12). Up to the height the
    /// system's glass keeps one look at, the field is that glass wherever the reader is.
    @Test func aFieldOfOneOrTwoLinesIsTheSystemsGlassWhereverTheReaderIs() {
        for height in [40.0, 40.67, 57.0, 64.0, 64.4] as [CGFloat] {
            #expect(ConversationComposerBacking.glassKeepsOneLook(fieldHeight: height), "\(height) pt")
            for behind in [false, true] {
                #expect(!ConversationComposerBacking.fieldDrawsItsSurface(fieldHeight: height, messagesBehind: behind, overBackdrop: false),
                        "\(height) pt, messages behind: \(behind)")
            }
        }
    }

    @Test func aTallerDraftDrawsItsSurfaceOverThePlainBackgroundOnly() {
        for height in [64.6, 68.0, 81.0, 200.0, 600.0] as [CGFloat] {
            #expect(!ConversationComposerBacking.glassKeepsOneLook(fieldHeight: height), "\(height) pt")
            #expect(ConversationComposerBacking.fieldDrawsItsSurface(fieldHeight: height, messagesBehind: false, overBackdrop: false))
            // Messages, a photo or a gradient behind it show through the glass, which no drawn color follows.
            #expect(!ConversationComposerBacking.fieldDrawsItsSurface(fieldHeight: height, messagesBehind: true, overBackdrop: false))
            #expect(!ConversationComposerBacking.fieldDrawsItsSurface(fieldHeight: height, messagesBehind: false, overBackdrop: true))
        }
    }

    @Test func aFieldNotLaidOutYetDrawsNothing() {
        #expect(!ConversationComposerBacking.fieldDrawsItsSurface(fieldHeight: 0, messagesBehind: false, overBackdrop: false))
    }
}
