import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A batch of records (a page, a long turn rebuilt from its records) appends each new tool call
/// without looking through every item for it. Looking made a batch quadratic: a 3,000-call turn
/// rebuilt in 4.7 s on the main actor, most of a long turn's cold fill (2026-12-19,
/// `ChatLongTurnMiddleLiveTests`'s trace). A call sent again still replaces its row.
@MainActor
@Suite struct ChatBatchToolIndexTests {
    static let at = SmoothChatTests.at

    static func call(_ id: String, _ title: String = "Run") -> AgentSessionEvent {
        .update(.toolCall(ACPToolCall(id: id, title: title, kind: .execute, status: .completed)))
    }

    static func tools(_ store: AgentChatStore) -> [ACPToolCall] {
        store.turns.flatMap(\.items).compactMap { if case .tool(let call) = $0 { call } else { nil } }
    }

    @Test func aLongTurnOfToolCallsAppliesInLinearTime() {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        let steps = 3_000
        var events: [AgentSessionEvent] = [
            .userMessage(text: "go", promptId: "p1", turnId: "t1", attachments: [], at: Self.at),
            .turnStarted(turnId: "t1", at: Self.at),
        ]
        events += (0 ..< steps).map { Self.call("c\($0)") }
        events.append(.turnResult(turnId: "t1", status: .completed, errorText: nil, at: Self.at))
        let began = ContinuousClock.now
        store.apply(.batch(events))
        let took = ContinuousClock.now - began
        #expect(Self.tools(store).map(\.id) == (0 ..< steps).map { "c\($0)" })
        // 4.7 s before (quadratic, a Debug simulator build); tens of ms now.
        #expect(took < .seconds(1), "a 3,000-call batch applied in \(took)")
    }

    @Test func aCallSentAgainInABatchReplacesItsRowAfterAnyEvent() {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch([
            .userMessage(text: "go", promptId: "p1", turnId: "t1", attachments: [], at: Self.at),
            .turnStarted(turnId: "t1", at: Self.at),
            Self.call("a", "first"),
            Self.call("b"),
            Self.call("a", "again"),
            // An event the index does not follow: the next call reads the turns again.
            .queued(text: "later", promptId: "p2", position: 0),
            Self.call("b", "again"),
            Self.call("c"),
        ]))
        // A call the store had before the batch is replaced by one in it.
        store.apply(.batch([Self.call("c", "again")]))
        #expect(Self.tools(store).map(\.id) == ["a", "b", "c"])
        #expect(Self.tools(store).map(\.title) == ["again", "again", "again"])
    }
}
