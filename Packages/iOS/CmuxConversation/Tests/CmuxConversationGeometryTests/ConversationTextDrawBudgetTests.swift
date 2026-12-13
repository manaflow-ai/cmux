import Testing
@testable import CmuxConversationGeometry

/// While the transcript moves, a turn of the main thread draws the text of two rows and then
/// only what fits in half a display frame; the rest waits for the next frame. A status-bar tap
/// showed a whole screen of new rows in one frame, drew every one's text in it, and held the
/// display for 45 to 283 ms (the Chief bench's `top-tap` phases, 2026-12-12).
@Suite struct ConversationTextDrawBudgetTests {
    static let frame = 1.0 / 60

    @Test func aTranscriptAtRestDrawsEveryRowAtOnce() {
        var budget = ConversationTextDrawBudget()
        budget.beginTurn(at: 10)
        // A conversation that opens: a screen of rows, long after the turn began, nothing moving.
        for _ in 0..<14 {
            #expect(budget.admits(at: 10.012, frameDuration: Self.frame))
        }
        #expect(budget.drawn == 14)
        #expect(budget.putOff == 0)
    }

    @Test func aMovingTranscriptDrawsWhatFitsInHalfAFrame() {
        var budget = ConversationTextDrawBudget()
        budget.transcriptMoved(at: 10)
        budget.beginTurn(at: 10)
        // A reader's scroll: three rows drawn early in the turn all fit.
        #expect(budget.admits(at: 10.001, frameDuration: Self.frame))
        #expect(budget.admits(at: 10.003, frameDuration: Self.frame))
        #expect(budget.admits(at: 10.005, frameDuration: Self.frame))
        // Past half the frame: the next row waits.
        #expect(!budget.admits(at: 10.009, frameDuration: Self.frame))
        #expect(budget.drawn == 3)
        #expect(budget.putOff == 1)
    }

    @Test func aJumpDrawsTwoRowsHoweverLateTheTurnIs() {
        var budget = ConversationTextDrawBudget()
        budget.transcriptMoved(at: 10)
        budget.beginTurn(at: 10)
        // The turn made a screen of cells first: 11 ms gone before the first text is drawn.
        #expect(budget.admits(at: 10.011, frameDuration: Self.frame))
        #expect(budget.admits(at: 10.012, frameDuration: Self.frame))
        for _ in 0..<10 {
            #expect(!budget.admits(at: 10.013, frameDuration: Self.frame))
        }
        #expect(budget.drawn == 2)
        #expect(budget.putOff == 10)
    }

    @Test func theNextTurnDrawsWhatWasPutOff() {
        var budget = ConversationTextDrawBudget()
        budget.transcriptMoved(at: 10)
        budget.beginTurn(at: 10)
        _ = budget.admits(at: 10.011, frameDuration: Self.frame)
        _ = budget.admits(at: 10.012, frameDuration: Self.frame)
        #expect(!budget.admits(at: 10.013, frameDuration: Self.frame))
        // The next display frame: a turn with nothing else in it.
        budget.beginTurn(at: 10.0167)
        #expect(budget.drawn == 0)
        #expect(budget.putOff == 0)
        for step in 0..<6 {
            #expect(budget.admits(at: 10.0167 + Double(step) * 0.001, frameDuration: Self.frame))
        }
    }

    @Test func aShorterFrameHasAShorterShare() {
        var budget = ConversationTextDrawBudget()
        budget.transcriptMoved(at: 10)
        budget.beginTurn(at: 10)
        _ = budget.admits(at: 10.001, frameDuration: 1.0 / 120)
        _ = budget.admits(at: 10.002, frameDuration: 1.0 / 120)
        // 5 ms into the turn: inside half of a 60 Hz frame, past half of a 120 Hz one.
        #expect(!budget.admits(at: 10.005, frameDuration: 1.0 / 120))
        #expect(budget.admits(at: 10.005, frameDuration: Self.frame))
    }

    @Test func theTranscriptStopsCountingAsMovingAQuarterSecondAfterItsLastMove() {
        var budget = ConversationTextDrawBudget()
        budget.transcriptMoved(at: 10)
        #expect(budget.isMoving(at: 10.2))
        #expect(!budget.isMoving(at: 10.25))
        budget.beginTurn(at: 10.3)
        // At rest again: what is left is drawn at once, however late the turn is.
        for _ in 0..<8 {
            #expect(budget.admits(at: 10.314, frameDuration: Self.frame))
        }
    }

    @Test func beforeAnyTurnIsSeenNothingWaits() {
        var budget = ConversationTextDrawBudget()
        budget.transcriptMoved(at: 10)
        // No turn has been seen yet (the first draw installs the watch): time spent reads zero.
        for _ in 0..<5 {
            #expect(budget.admits(at: 10.1, frameDuration: Self.frame))
        }
    }
}
