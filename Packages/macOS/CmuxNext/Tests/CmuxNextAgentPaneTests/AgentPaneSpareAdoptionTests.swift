import Foundation
import CmuxNextSettings
import Testing
@testable import CmuxNextAgentPane

/// Which tab opening an existing chat adopts the prewarmed New Tab page, and when that page may
/// serve one (CmuxNextApp's SpareSessionAdoptionTests drive the tab store end to end).
@Suite
struct AgentPaneSpareAdoptionTests {
    /// HQ#5914 finding 1, review of #27759: a spare whose client is still connecting is not taken
    /// for an existing chat (the open would wait behind its chat list), nor in Low Power Mode or
    /// at serious thermal state (each open would make another page).
    @Test func whichSpareServesAChat() {
        func serves(handshake: Bool = true, painted: Bool = true, clientReady: Bool = true, lowPower: Bool = false,
                    thermal: ProcessInfo.ThermalState = .nominal) -> Bool {
            AgentPaneSpareReadiness(handshake: handshake, painted: painted, clientReady: clientReady,
                                    lowPower: lowPower, thermal: thermal).servesChat
        }
        #expect(serves())
        #expect(serves(thermal: .fair))
        #expect(!serves(handshake: false))
        #expect(!serves(painted: false))
        #expect(!serves(clientReady: false))
        #expect(!serves(lowPower: true))
        #expect(!serves(thermal: .serious))
        #expect(!serves(thermal: .critical))
    }

    /// Only a chat of this Mac's acpmux with a session, and nothing its own handshake must carry.
    @Test func theDecision() {
        func adopts(thisMac: Bool = true, session: String? = "s", newTabPage: Bool = false,
                    seeded: Bool = false, wake: Bool = false, chief: Bool = false) -> String? {
            AgentPaneSpareAdoption(thisMac: thisMac, session: session, newTabPage: newTabPage, seeded: seeded, wake: wake)
                .adopted(chiefKeeps: { _ in chief })
        }
        #expect(adopts() == "s")
        // Another machine's chat, or a Chief home's (the App's `AgentPaneHostKind` .remote, .chief).
        #expect(adopts(thisMac: false) == nil)
        #expect(adopts(session: nil) == nil)
        #expect(adopts(session: "") == nil)
        #expect(adopts(newTabPage: true) == nil)
        #expect(adopts(seeded: true) == nil)
        #expect(adopts(wake: true) == nil)
        #expect(adopts(chief: true) == nil)
    }

    /// The adopt event carries the chat's kept tail, so the page draws it in the event's own render
    /// instead of asking the host for it (`chat.tail.get`, a round trip raced against 250 ms that a
    /// busy main thread loses, leaving the pane empty until acpmux's attach answers).
    @Test func theAdoptEventCarriesTheChatsTail() throws {
        let tail: JSONValue = .object(["events": .array([.object(["seq": .number(1), "kind": .string("user_message")])]),
                                       "historyExhausted": .bool(true)])
        let text = AgentPaneView.adoptEventDetail(session: "s-1", revealTurn: "subagent:a", tail: tail)
        let detail = try #require(JSONValue(foundation: try JSONSerialization.jsonObject(with: Data(text.utf8))))
        #expect(detail["sessionId"] == .string("s-1"))
        #expect(detail["revealTurn"] == .string("subagent:a"))
        #expect(detail["tail"] == tail)
        // No tail kept: the detail names none, and the page asks the host as before.
        let bare = AgentPaneView.adoptEventDetail(session: "s-1", revealTurn: nil, tail: nil)
        let parsed = try #require(JSONValue(foundation: try JSONSerialization.jsonObject(with: Data(bare.utf8))))
        #expect(parsed == .object(["sessionId": .string("s-1")]))
    }

    /// Post-launch default capacity is 2 (launch keeps 1 until used), and existing-chat adoption keeps 1 primary
    /// spare reserved for `Cmd-T` whenever `capacity >= 2` while taking secondary spares first.
    @Test func slotPolicyReservesPrimarySpareForNewTabAtDefaultCapacity() {
        var slot = AgentPaneSpareSlot<String>(capacity: AgentPaneSpareSlot<String>.defaultCapacity)
        #expect(slot.capacity == 2)
        #expect(slot.targetCount(used: false) == 1)
        #expect(slot.targetCount(used: true) == 2)
        #expect(slot.wantsWarm(used: false))
        #expect(slot.reservedForNewTab == 1)

        slot.parked("primary")
        #expect(!slot.wantsWarm(used: false))
        #expect(slot.wantsWarm(used: true))
        #expect(!slot.needsBoundedWarm(used: false))
        #expect(slot.needsBoundedWarm(used: true))
        #expect(slot.secondary == nil)
        #expect(slot.hoverSpare == "primary")
        #expect(slot.existingChatCandidates.isEmpty)
        #expect(slot.takeForExistingChat(where: { _ in true }) == nil)
        #expect(slot.peek == "primary")

        slot.parked("secondary")
        #expect(!slot.wantsWarm(used: true))
        #expect(!slot.needsBoundedWarm(used: true))
        #expect(slot.secondary == "secondary")
        #expect(slot.hoverSpare == "secondary")
        #expect(Array(slot.existingChatCandidates) == ["secondary"])
        #expect(slot.takeForExistingChat(where: { $0 == "primary" }) == nil)
        #expect(slot.takeForExistingChat(where: { $0 == "secondary" }) == "secondary")
        #expect(slot.all == ["primary"])

        // Explicit capacity 1 reserves 0 spares, preserving single-spare chat adoption.
        var single = AgentPaneSpareSlot<String>(capacity: 1)
        single.parked("only")
        #expect(single.reservedForNewTab == 0)
        #expect(single.secondary == nil)
        #expect(single.takeForExistingChat(where: { _ in true }) == "only")
        #expect(single.all.isEmpty)
    }

    /// `take(scoring:)` prefers higher-scoring spares and breaks ties FIFO (oldest first).
    @Test func slotTakeScoringPrefersHighestScoreThenFIFO() {
        var slot = AgentPaneSpareSlot<String>(capacity: 3)
        slot.parked("cold-wrong-size")
        slot.parked("hot-exact-1")
        slot.parked("hot-exact-2")
        let scores = ["cold-wrong-size": 0, "hot-exact-1": 7, "hot-exact-2": 7]
        #expect(slot.take(scoring: { scores[$0, default: 0] }) == "hot-exact-1")
        #expect(slot.take(scoring: { scores[$0, default: 0] }) == "hot-exact-2")
        #expect(slot.take(scoring: { scores[$0, default: 0] }) == "cold-wrong-size")
        #expect(slot.take(scoring: { scores[$0, default: 0] }) == nil)
    }
}
