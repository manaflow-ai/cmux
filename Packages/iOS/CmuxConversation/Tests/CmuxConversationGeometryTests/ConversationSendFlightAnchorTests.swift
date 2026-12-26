import CoreGraphics
import Testing
@testable import CmuxConversationGeometry

struct ConversationSendFlightAnchorTests {
    @Test
    func overlayFollowsTheDestinationRowDeltaDuringInsetHandoff() {
        let before = CGFloat(420)
        let after = CGFloat(936)
        #expect(ConversationSendFlightAnchor.screenDelta(previousRowTop: before, currentRowTop: after) == 516)
    }

    @Test
    func overlayDoesNotReverseWhenTheRowMovesBackWithTheKeyboard() {
        let before = CGFloat(936)
        let after = CGFloat(420)
        #expect(ConversationSendFlightAnchor.screenDelta(previousRowTop: before, currentRowTop: after) == -516)
    }
}
