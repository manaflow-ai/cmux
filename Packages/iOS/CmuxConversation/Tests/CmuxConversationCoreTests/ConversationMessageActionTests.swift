import Foundation
import Testing
@testable import CmuxConversationCore

/// The app's button under one message ("Try Again" under a failed reply): only that message's row
/// is drawn again when it comes or goes, every observer hears of it (also when an observer set it),
/// and a tap runs the action only while it is still the one shown.
@MainActor
@Suite struct ConversationMessageActionTests {
    func loadedStore() async throws -> ConversationStore {
        let backend = ScriptedBackend(total: 40)
        let store = ConversationStore(backend: backend, pageSize: 30, clock: ImmediateClock())
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        return store
    }

    @Test func theActionRedrawsOnlyItsMessageAndRunsWhileShown() async throws {
        let store = try await loadedStore()
        let last = store.messages.count - 1
        let target = store.messages[last].id
        var changes: [ConversationStoreChange] = []
        _ = store.addObserver { changes.append($0) }
        var runs = 0
        let revision = store.transcriptRevision

        store.setMessageAction(ConversationMessageAction(messageID: target, title: "Try Again")) { runs += 1 }
        #expect(store.messageAction == ConversationMessageAction(messageID: target, title: "Try Again"))
        #expect(store.unchangedMessagePrefix(since: revision) == last)
        #expect(changes == [.live(insertedRowIDs: [], sentByMe: false)])

        // The same action again changes nothing on screen.
        store.setMessageAction(ConversationMessageAction(messageID: target, title: "Try Again")) { runs += 1 }
        #expect(changes.count == 1)

        store.performMessageAction(messageID: store.messages[0].id)
        #expect(runs == 0)
        store.performMessageAction(messageID: target)
        #expect(runs == 1)

        store.setMessageAction(nil, perform: nil)
        #expect(store.messageAction == nil)
        #expect(changes.count == 2)
        store.performMessageAction(messageID: target)
        #expect(runs == 1)
    }

    /// An app sets the action from its own observer (Chief's session works it out on every
    /// change): the observers that ran before it saw the old state, so all hear of it after.
    @Test func anActionSetFromAnObserverIsToldToEveryObserver() async throws {
        let store = try await loadedStore()
        let target = try #require(store.messages.last).id
        var first: [ConversationStoreChange] = []
        _ = store.addObserver { first.append($0) }
        _ = store.addObserver { [weak store] _ in
            guard let store, store.messageAction == nil else { return }
            store.setMessageAction(ConversationMessageAction(messageID: target, title: "Try Again")) {}
        }
        store.apply(.typing(participantID: "lc", isTyping: true))
        #expect(store.messageAction?.messageID == target)
        #expect(first == [.typing, .live(insertedRowIDs: [], sentByMe: false)])
    }
}
