import Foundation
import Testing
@testable import CmuxConversationCore

/// A new link to the same conversation (the iPhone app back after a minute away) rebinds the store
/// that shows instead of making a new one (``ConversationStore/rebind(to:)``): its rows, its window
/// and its observers stay, and the new backend's first connection recovers the window as a lagged
/// reconnect does.
@MainActor
@Suite struct ConversationStoreRebindTests {
    @Test func aRebindKeepsTheRowsAndRecoversFromTheNewBackend() async throws {
        let old = ScriptedBackend(total: 50)
        let store = ConversationStore(backend: old, pageSize: 20)
        defer { store.stop() }
        store.start()
        old.emit(.connected(info: old.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        #expect(store.messages.compactMap(\.seq) == Array(31...50))
        var resets = 0
        store.addObserver { change in if case .reset = change { resets += 1 } }

        // The new link's backend has three more messages; it says nothing about a lag.
        let new = ScriptedBackend(total: 53)
        store.rebind(to: new)
        #expect(store.connection == .reconnecting)
        #expect(store.messages.compactMap(\.seq) == Array(31...50), "the rows stay while the new link comes up")
        new.emit(.connected(info: new.info, meID: "me", lagged: false))
        try await waitUntil { store.message(id: "m53") != nil }
        #expect(store.messages.compactMap(\.seq) == Array(31...53))
        #expect(store.connection == .connected)
        #expect(resets == 0, "the window is recovered in place, not replaced")
    }

    @Test func theOldBackendsEventsNoLongerApply() async throws {
        let old = ScriptedBackend(total: 10)
        let store = ConversationStore(backend: old, pageSize: 20)
        defer { store.stop() }
        store.start()
        old.emit(.connected(info: old.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }

        let new = ScriptedBackend(total: 10)
        store.rebind(to: new)
        old.emit(.message(old.makeMessage(seq: 99, sender: "lc"), eventSeq: 1))
        new.emit(.connected(info: new.info, meID: "me", lagged: false))
        try await waitUntil { store.connection == .connected }
        // The new backend's live stream numbers its events from its own start.
        new.emit(.message(new.makeMessage(seq: 11, sender: "lc"), eventSeq: 1))
        try await waitUntil { store.message(id: "m11") != nil }
        #expect(store.message(id: "m99") == nil, "a closed backend's late event is dropped")
    }

    @Test func aSendWaitingForTheConnectionGoesOutOnTheNewBackend() async throws {
        let old = ScriptedBackend(total: 5)
        let store = ConversationStore(backend: old, pageSize: 20, makeClientMessageID: { "client-r" })
        defer { store.stop() }
        store.start()
        old.emit(.connected(info: old.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        old.emit(.disconnected(reason: "link dropped"))
        try await waitUntil { store.connection == .reconnecting }
        store.sendWhenConnected(ConversationComposeMessage(text: "after the link"))

        let new = ScriptedBackend(total: 5)
        store.rebind(to: new)
        new.emit(.connected(info: new.info, meID: "me", lagged: false))
        try await waitUntil { new.sentClientIDs == ["client-r"] }
        #expect(old.sentClientIDs.isEmpty)
    }

    @Test func aRebindOntoAnotherConversationDropsTheOldWindow() async throws {
        let old = ScriptedBackend(total: 50)
        let store = ConversationStore(backend: old, pageSize: 20)
        defer { store.stop() }
        store.start()
        old.emit(.connected(info: old.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }

        // The new link's backend talks about another conversation with a short history of its own.
        let new = ScriptedBackend(total: 3)
        store.rebind(to: new)
        let other = ConversationInfo(id: "h", title: "other", kind: old.info.kind, participants: old.info.participants)
        new.emit(.connected(info: other, meID: "me", lagged: false))
        try await waitUntil { store.info?.id == "h" && store.hasLoadedNewest && store.message(id: "m50") == nil }
        #expect(store.messages.compactMap(\.seq) == [1, 2, 3], "only the new conversation's rows")
    }
}
