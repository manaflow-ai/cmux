import Foundation
import Testing
@testable import CmuxHomeCore

/// A Home cache can hold messages past the owner's end when the owner's
/// history was rolled back (a chat moved to another Mac and back reuses seq
/// numbers). Those must not stay below the fetched tail.
@Suite struct TranscriptWindowRolledBackTailTests {
    let conv = ConversationID("conv_a")

    func message(_ seq: Seq, at seconds: Double) -> Message {
        Message(id: MessageID("m\(seq)-\(Int(seconds))"), conversation: conv, seq: seq,
                clientMessageID: IdempotencyKey("k\(seq)-\(Int(seconds))"), author: ParticipantID("user_me"),
                parts: [.text("t\(seq)")], createdAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func cachedMessagesFromARolledBackHistoryLeaveOnAdopt() {
        // Cache: 1...5 written early, then 6...8 from the rolled-back history.
        var window = TranscriptWindow(messages: (1...8).map { message(Seq($0), at: Double($0)) })
        // The owner's real history reuses 6 and 7 later and ends at 7.
        let page = (1...5).map { message(Seq($0), at: Double($0)) } + [message(6, at: 100), message(7, at: 101)]
        let joined = window.adopt(page: page)
        #expect(joined == true)
        #expect(window.messages.map(\.seq) == [1, 2, 3, 4, 5, 6, 7])
        #expect(window.messages.last?.createdAt == Date(timeIntervalSince1970: 101))
    }

    @Test func liveMessagesNewerThanThePageStay() {
        var window = TranscriptWindow.loading()
        let buffered = window.apply(message(8, at: 102)) // arrived live while the tail was read
        #expect(buffered == true)
        let page = (1...7).map { message(Seq($0), at: Double(100 + $0 - 7)) }
        let joined = window.adopt(page: page)
        #expect(joined == true)
        #expect(window.messages.map(\.seq) == [1, 2, 3, 4, 5, 6, 7, 8])
    }
}
