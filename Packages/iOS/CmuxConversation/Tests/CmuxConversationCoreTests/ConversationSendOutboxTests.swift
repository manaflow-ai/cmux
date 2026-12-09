import Foundation
import Testing
@testable import CmuxConversationCore

/// The store's side of a send outbox (``ConversationSendOutbox``; the phone's Chief keeps the rules
/// in Rust): a failure the outbox holds shows as waiting, never Not Delivered; a resend goes out under
/// the same client id; an acknowledgment from any source ends the wait; a row carried to a new store
/// keeps its id. cmux-next-ios T23 (Aziz, 2026-12-05: Chief messages on 5G "end up not delivered,
/// then get sent a few seconds later or get sent on second attempt").
@MainActor
@Suite struct ConversationSendOutboxTests {
    /// Waits every failure it is told about, and records what the store reports.
    final class RecordingOutbox: ConversationSendOutbox {
        var willSend: [String] = []
        var failed: [String] = []
        var delivered: [String] = []
        var dropped: [String] = []
        var answer: ConversationDelivery = .waiting("Waiting for Studio…")

        func willSend(clientID: String) { willSend.append(clientID) }
        func sendFailed(clientID: String, error: any Error) -> ConversationDelivery {
            failed.append(clientID)
            return answer
        }
        func delivered(clientID: String) { delivered.append(clientID) }
        func dropped(clientID: String) { dropped.append(clientID) }
    }

    private func connectedStore(_ backend: ScriptedBackend, id: String) async throws -> ConversationStore {
        let store = ConversationStore(backend: backend, pageSize: 30, makeClientMessageID: { id })
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        return store
    }

    @Test func aFailureTheOutboxHoldsWaitsAndItsResendReusesTheClientID() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = try await connectedStore(backend, id: "c-wait")
        let outbox = RecordingOutbox()
        store.sendOutbox = outbox

        backend.failNextSend = true
        let rowID = try #require(store.send(text: "did the build finish?"))
        try await waitUntil { outbox.failed == ["c-wait"] }
        let row = try #require(store.message(rowID: rowID))
        #expect(row.delivery == .waiting("Waiting for Studio…"))
        #expect(row.delivery?.isFailed == false, "never Not Delivered while it waits")
        // The transcript says so under the bubble, not Not Delivered.
        let plan = ConversationRunPlan(messages: store.messages, meID: "me", range: 0..<store.messages.count)
        let index = try #require(store.messages.firstIndex { $0.rowID == rowID })
        #expect(plan.entries[index].status == .waiting("Waiting for Studio…"))

        #expect(store.resend(clientID: "c-wait"))
        try await waitUntil { store.message(rowID: rowID)?.seq != nil }
        #expect(backend.sentClientIDs == ["c-wait", "c-wait"], "the same client id: the service replays a copy it has")
        #expect(outbox.willSend == ["c-wait", "c-wait"])
        #expect(outbox.delivered.contains("c-wait"))
    }

    @Test func aResendOfARowNotWaitingSendsNothing() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = try await connectedStore(backend, id: "c-busy")
        let outbox = RecordingOutbox()
        store.sendOutbox = outbox
        backend.holdSend = true
        _ = try #require(store.send(text: "in flight"))
        try await waitUntil { backend.sentClientIDs == ["c-busy"] }
        #expect(store.resend(clientID: "c-busy"), "the row is there")
        #expect(!store.resend(clientID: "nobody"), "no such row")
        backend.releaseSend()
        try await waitUntil { store.messages.contains { $0.clientMessageID == "c-busy" && $0.seq != nil } }
        #expect(backend.sentClientIDs == ["c-busy"], "one attempt at a time")
    }

    @Test func anEventForTheMessageEndsTheWait() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = try await connectedStore(backend, id: "c-landed")
        let outbox = RecordingOutbox()
        store.sendOutbox = outbox
        backend.failNextSend = true
        let rowID = try #require(store.send(text: "ship it"))
        try await waitUntil { store.message(rowID: rowID)?.delivery?.isWaiting == true }
        // The service had it after all: its event names the client id.
        var landed = backend.makeMessage(seq: 6, sender: "me")
        landed.clientMessageID = "c-landed"
        landed.text = "ship it"
        landed.delivery = .delivered
        store.apply(.message(landed, eventSeq: 1))
        #expect(store.message(rowID: rowID)?.delivery == .delivered)
        #expect(store.message(rowID: rowID)?.seq == 6)
        #expect(outbox.delivered.contains("c-landed"))
    }

    @Test func aRefusalIsNotDelivered() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = try await connectedStore(backend, id: "c-no")
        let outbox = RecordingOutbox()
        outbox.answer = .failed("forbidden")
        store.sendOutbox = outbox
        backend.failNextSend = true
        let rowID = try #require(store.send(text: "nope"))
        try await waitUntil { store.message(rowID: rowID)?.delivery?.isFailed == true }
        store.resend(clientID: "c-no")
        #expect(store.message(rowID: rowID)?.delivery?.isFailed == true, "a resend never revives a refusal")
        #expect(backend.sentClientIDs == ["c-no"], "only Try Again sends it again")
    }

    @Test func aRowCarriedToANewStoreKeepsItsClientIDAndWaits() async throws {
        let backend = ScriptedBackend(total: 5)
        let old = try await connectedStore(backend, id: "c-carry")
        backend.failNextSend = true
        let outbox = RecordingOutbox() // the store holds its outbox weakly
        old.sendOutbox = outbox
        let rowID = try #require(old.send(text: "carried"))
        try await waitUntil { old.message(rowID: rowID)?.delivery?.isWaiting == true }
        let unsent = old.messages.filter { $0.seq == nil }

        let fresh = ConversationStore(backend: backend, pageSize: 30)
        fresh.adoptUnsent(unsent, waiting: "Waiting for Studio…")
        let carried = try #require(fresh.messages.first { $0.clientMessageID == "c-carry" })
        #expect(carried.delivery == .waiting("Waiting for Studio…"))
        fresh.setUnsentDelivery(clientID: "c-carry", .failed("waited too long"))
        #expect(fresh.messages.first { $0.clientMessageID == "c-carry" }?.delivery?.isFailed == true)
    }

    /// The service had the message (its answer was what got lost): a new store's first page names it
    /// while the carried copy still waits. One row, the service's, and the outbox lets it go.
    @Test func aCarriedRowTheServiceAlreadyHasShowsOnce() async throws {
        let backend = ScriptedBackend(total: 6)
        var landed = backend.makeMessage(seq: 6, sender: "me")
        landed.clientMessageID = "c-landed"
        landed.text = "ship the notes"
        landed.delivery = .delivered
        backend.setHistoryMessage(landed)
        let outbox = RecordingOutbox()
        let store = ConversationStore(backend: backend, pageSize: 30)
        store.sendOutbox = outbox
        let waiting = ConversationMessage(id: "local:c-landed", seq: nil, clientMessageID: "c-landed", senderID: "me",
                                          sentAt: Date(), text: "ship the notes", delivery: .sending)
        store.adoptUnsent([waiting], waiting: "Waiting for Studio…")
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        let rows = store.messages.filter { $0.clientMessageID == "c-landed" }
        #expect(rows.count == 1, "one bubble, not the service's and a waiting copy")
        #expect(rows.first?.seq == 6)
        #expect(outbox.delivered.contains("c-landed"))
    }

    @Test func deletingAWaitingMessageTellsTheOutbox() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = try await connectedStore(backend, id: "c-gone")
        let outbox = RecordingOutbox()
        store.sendOutbox = outbox
        backend.failNextSend = true
        let rowID = try #require(store.send(text: "never mind"))
        try await waitUntil { store.message(rowID: rowID)?.delivery?.isWaiting == true }
        store.deleteLocally(rowIDs: [rowID])
        #expect(outbox.dropped == ["c-gone"])
    }

    @Test func anAcknowledgmentClearsAWait() {
        #expect(ConversationStore.maxDelivery(.waiting("w"), .delivered) == .delivered)
        #expect(ConversationStore.maxDelivery(.waiting("w"), .sending) == .sending)
        #expect(ConversationStore.maxDelivery(.delivered, .waiting("w")) == .delivered)
    }
}
