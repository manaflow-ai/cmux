#if os(iOS) && DEBUG
import Testing
@testable import CmuxMobileChief

/// Where an open's response ends for the bench (`ChiefBenchOpenResponse`).
@Suite struct ChiefBenchOpenResponseTests {
    typealias Response = ChiefBenchOpenResponse

    /// The callback ran after the whole switch: that frame shows it, and the next ends the response.
    @Test func theFrameAfterTheOneThatShowsItEndsTheResponse() {
        var response = Response()
        #expect(!response.frame(timestamp: 10.000, requested: 10.010, onScreen: false))
        #expect(response.frame(timestamp: 10.087, requested: 10.010, onScreen: true), "the open's time is taken here")
        #expect(response.seen && !response.ended, "the commit can still follow this frame's callback")
        #expect(!response.frame(timestamp: 10.104, requested: 10.010, onScreen: true))
        #expect(response.ended)
    }

    /// The run of 2026-12-12: a callback that was waiting when the tab was switched ran after the
    /// turn that put the kept conversation back in the window and before the commit. Its
    /// timestamp is before the request (the open read -7 ms): it does not show the open, and
    /// the commit's frame stays in the response.
    @Test func aFrameFromBeforeTheRequestDoesNotShowTheOpen() {
        var response = Response()
        #expect(!response.frame(timestamp: 10.026, requested: 10.033, onScreen: true))
        #expect(!response.seen && !response.ended)
        // The commit ran: 18.4 ms, in the frame that shows the conversation.
        #expect(response.frame(timestamp: 10.131, requested: 10.033, onScreen: true))
        #expect(!response.ended, "the frame that shows it is a response frame")
        #expect(!response.frame(timestamp: 10.159, requested: 10.033, onScreen: true))
        #expect(response.ended)
    }

    /// A cold open: frames pass before the screen exists, and none of them ends the response.
    @Test func framesBeforeTheConversationIsOnScreenAreTheResponse() {
        var response = Response()
        for step in 0..<12 {
            #expect(!response.frame(timestamp: 5 + Double(step) / 60, requested: 5, onScreen: false))
        }
        #expect(!response.seen && !response.ended)
    }
}
#endif
