import Foundation
import Testing
@testable import CmuxConversationCore

/// A live change (an arrival, a tapback, a receipt, typing) touches the end
/// of a long transcript; the store says how much of the front is untouched,
/// so the transcript rebuilds only the rows after it.
@MainActor
@Suite struct ConversationTranscriptJournalTests {
    func loadedStore(total: Int = 40) async throws -> (ConversationStore, ScriptedBackend) {
        let backend = ScriptedBackend(total: total)
        let store = ConversationStore(backend: backend, pageSize: 30, clock: ImmediateClock())
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        return (store, backend)
    }

    @Test func anArrivalLeavesEveryEarlierMessageUnchanged() async throws {
        let (store, backend) = try await loadedStore()
        let count = store.messages.count
        let revision = store.transcriptRevision
        store.apply(.message(backend.makeMessage(seq: 41, sender: "lc"), eventSeq: 500))
        #expect(store.messages.count == count + 1)
        #expect(store.transcriptRevision != revision)
        #expect(store.unchangedMessagePrefix(since: revision) == count)
    }

    @Test func aTapbackOnAnOlderMessageChangesItAndNothingBefore() async throws {
        let (store, _) = try await loadedStore()
        let revision = store.transcriptRevision
        var target = store.messages[7]
        target.reactions = [ConversationReactionMark(participantID: "lc", reaction: .heart)]
        store.apply(.message(target, eventSeq: 500))
        #expect(store.messages[7].reactions.count == 1)
        #expect(store.unchangedMessagePrefix(since: revision) == 7)
        // Several changes since: the lowest one counts.
        var later = store.messages[20]
        later.text = "edited"
        store.apply(.message(later, eventSeq: 501))
        #expect(store.unchangedMessagePrefix(since: revision) == 7)
    }

    @Test func nothingChangedSinceTheRevisionKeepsEveryMessage() async throws {
        let (store, _) = try await loadedStore()
        let revision = store.transcriptRevision
        store.apply(.typing(participantID: "lc", isTyping: true))
        #expect(store.unchangedMessagePrefix(since: revision) == store.messages.count)
    }

    @Test func aRevisionOlderThanTheJournalIsUnknown() async throws {
        let (store, backend) = try await loadedStore()
        let revision = store.transcriptRevision
        for seq in 41...300 {
            store.apply(.message(backend.makeMessage(seq: seq, sender: "lc"), eventSeq: 500 + seq))
        }
        #expect(store.unchangedMessagePrefix(since: revision) == 0)
    }

    @Test func anOlderPageChangesEverything() async throws {
        let (store, _) = try await loadedStore()
        let revision = store.transcriptRevision
        store.loadOlder()
        try await waitUntil { store.messages.count == 40 }
        #expect(store.unchangedMessagePrefix(since: revision) == 0)
    }

    /// A page that lands above the window moves every message under it and changes none:
    /// what keeps the device's history compares the page alone, not the window. Before,
    /// each landed page compared (and copied) every loaded message on the main thread,
    /// about a sixth of its time for a reader paging through a long history.
    @Test func anOlderPageLeavesTheMessagesUnderItAsTheyWere() async throws {
        let (store, backend) = try await loadedStore()
        let loaded = store.messages.count
        let revision = store.transcriptRevision
        store.loadOlder()
        try await waitUntil { store.messages.count == 40 }
        #expect(store.unchangedMessageSuffix(since: revision) == loaded)
        // And a second change since counts too: an arrival at the end leaves no end unchanged.
        store.apply(.message(backend.makeMessage(seq: 41, sender: "lc"), eventSeq: 500))
        #expect(store.unchangedMessageSuffix(since: revision) == 0)
    }

    @Test func theOldestSideGoingLeavesTheRestAsItWas() async throws {
        let (store, _) = try await loadedStore()
        let revision = store.transcriptRevision
        #expect(store.trimOlder(keepingNewest: 10))
        #expect(store.messages.count == 10)
        #expect(store.unchangedMessageSuffix(since: revision) == 10)
    }

    @Test func anArrivalOrAnEditLeavesNoEndUnchanged() async throws {
        let (store, backend) = try await loadedStore()
        var revision = store.transcriptRevision
        #expect(store.unchangedMessageSuffix(since: revision) == store.messages.count)
        store.apply(.message(backend.makeMessage(seq: 41, sender: "lc"), eventSeq: 500))
        #expect(store.unchangedMessageSuffix(since: revision) == 0)
        revision = store.transcriptRevision
        var edited = store.messages[7]
        edited.text = "edited"
        store.apply(.message(edited, eventSeq: 501))
        #expect(store.unchangedMessageSuffix(since: revision) == 0)
    }

    @Test func translationChangesEveryRow() async throws {
        let (store, _) = try await loadedStore()
        let revision = store.transcriptRevision
        store.translationsDidChange()
        #expect(store.unchangedMessagePrefix(since: revision) == 0)
    }
}
