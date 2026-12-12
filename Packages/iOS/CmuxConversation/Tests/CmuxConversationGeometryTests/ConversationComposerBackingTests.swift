import CoreGraphics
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
}
