import CmuxConversationCore
import Foundation
import Observation
import Testing
#if canImport(UIKit)
import UIKit
#endif
@testable import CmuxMobileChief

/// The conversations list sits under an open Chief conversation, and SwiftUI draws it again for
/// every change of what it reads from the session. The Chief bench's main-thread samples showed
/// that list taking about half the busy time of a burst (a redraw for every arriving message)
/// and more than half of a streaming reply's (a redraw for every frame of text). These pin what
/// the list is told, and when.
@Suite @MainActor struct ChiefListPublishTests {
    private func message(_ index: Int) -> ConversationMessage {
        ConversationMessage(id: "m\(index)", seq: index, clientMessageID: "chief-\(index)",
                            senderID: ChiefIdentity.standard.chiefID, sentAt: Date(), text: "message \(index)?")
    }

    @Test func aBurstInTheOpenConversationReachesTheListOnceItIsOver() async throws {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        defer { session.store.stop() }
        // Long enough that nothing publishes by time during the test.
        session.listPublishDelay = .seconds(600)
        session.listPublishInterval = .seconds(600)
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        let changes = ListChanges()
        changes.watch {
            _ = session.lastMessage
            _ = session.unreadCount
            // Home's row and its Needs You filter: both read what the open conversation has seen.
            _ = session.needsYou
        }
        for index in 1...40 {
            backend.continuation.yield(.message(message(index), eventSeq: index))
            if index % 8 == 0 {
                // Several arrivals, each its own change of the store.
                try await waitUntil("message \(index) in the transcript") { session.store.messages.last?.id == "m\(index)" }
            }
        }
        #expect(session.store.messages.last?.id == "m40")
        await changes.settle()
        #expect(session.lastMessage == nil, "the list is not told while the burst arrives in the open conversation")
        #expect(changes.count == 0)
        // The person leaves the conversation: the list shows the newest message at once.
        session.isVisible = false
        #expect(session.lastMessage?.id == "m40")
        #expect(session.unreadCount == session.store.unreadCount)
        // Every one of them was seen in the open conversation: Chief's question does not wait.
        #expect(!session.isWaitingOnYou)
    }

    /// A write to UserDefaults tells everything that follows the defaults (the settings store,
    /// each `@AppStorage` under a dotted key), and SwiftUI then draws the app again under the
    /// open conversation: once for every arriving message, while the seen marker was written
    /// for each (the Chief bench's samples: 50 to 70% of the main thread's busy time in every
    /// phase in which messages arrive).
    @Test func theSeenMarkerIsWrittenDownOnceTheBurstIsOverNotForEachMessage() async throws {
        let suite = "chief-seen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ChiefPreferences(defaults: defaults)
        let writes = DefaultsWrites(defaults)
        let backend = LiveReplyBackend()
        // Its own notification center: another test's session leaving the foreground is not this one's.
        let center = NotificationCenter()
        let session = ChiefSession(backend: backend, preferences: preferences, notifications: center)
        defer { session.store.stop() }
        session.listPublishDelay = .seconds(600)
        session.listPublishInterval = .seconds(600)
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        let id = try #require(session.conversationID)
        let before = writes.count
        for index in 1...40 {
            backend.continuation.yield(.message(message(index), eventSeq: index))
            if index % 8 == 0 {
                try await waitUntil("message \(index) in the transcript") { session.store.messages.last?.id == "m\(index)" }
            }
        }
        #expect(writes.count == before, "nothing is written to the defaults while the burst arrives")
        #expect(preferences.seenMessageID(id) == nil)
        // Leaving the conversation writes what was seen in it, once.
        session.isVisible = false
        #expect(preferences.seenMessageID(id) == "m40")
        #expect(writes.count > before)
    }

    /// The marker is the newest message seen in one conversation. A session that moved to
    /// another conversation with its screen off (another Chief, another account) wrote the
    /// first conversation's message down as the second one's at the next moment the marker is
    /// kept, so a question of the second that had been seen asked again.
    @Test func theSeenMarkerStaysWithTheConversationItWasSeenIn() async throws {
        let suite = "chief-seen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ChiefPreferences(defaults: defaults)
        let first = LiveReplyBackend()
        let session = ChiefSession(backend: first, preferences: preferences, notifications: NotificationCenter())
        defer { session.store.stop() }
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        first.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the message in the transcript") { session.store.messages.last?.id == "m1" }
        session.isVisible = false
        #expect(preferences.seenMessageID("conversation-1") == "m1")
        // Another conversation, its screen off: nothing of it has been seen.
        let second = LiveReplyBackend(conversationID: "conversation-2")
        session.use(second)
        try await waitUntil("the second conversation") { session.conversationID == "conversation-2" && session.store.hasLoadedNewest }
        second.continuation.yield(.message(message(2), eventSeq: 1))
        try await waitUntil("its message in the transcript") { session.store.messages.last?.id == "m2" }
        // Moving on keeps the marker (as leaving the foreground does).
        session.use(LiveReplyBackend(conversationID: "conversation-3"))
        #expect(preferences.seenMessageID("conversation-2") == nil)
        #expect(preferences.seenMessageID("conversation-1") == "m1")
    }

    /// The write used to follow the last message by a second, with the conversation still
    /// open: one redraw of the whole app under it after every reply (the bench's late frame at
    /// the end of a reply, 2026-12-10).
    @Test func nothingIsWrittenDownWhileTheConversationStaysOpen() async throws {
        let suite = "chief-seen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ChiefPreferences(defaults: defaults)
        let writes = DefaultsWrites(defaults)
        let backend = LiveReplyBackend()
        // Its own notification center: another test's session leaving the foreground is not this one's.
        let center = NotificationCenter()
        let session = ChiefSession(backend: backend, preferences: preferences, notifications: center)
        defer { session.store.stop() }
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        let id = try #require(session.conversationID)
        let before = writes.count
        backend.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the message in the transcript") { session.store.messages.last?.id == "m1" }
        // Longer than the write ever waited after a message.
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(writes.count == before, "a reply seen in the open conversation writes nothing to the defaults")
        #expect(preferences.seenMessageID(id) == nil)
    }

    /// The counter the two tests above read. A change posted off the main thread is counted
    /// there, and a counter that is gone hears nothing: before, the first post here ended the
    /// test process with a trap, as a later suite's defaults did to a counter left behind.
    @Test func theWriteCounterCountsOnAnyThreadAndLeavesWithItsTest() async throws {
        let suite = "chief-seen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var writes: DefaultsWrites? = DefaultsWrites(defaults)
        let change = OffMainChange(defaults: defaults)
        await change.post()
        #expect(writes?.count == 1)
        writes = nil
        // Nothing is left in the center to hear this one.
        await change.post()
    }

    #if canImport(UIKit)
    /// The conversation stays open and the app is left (the app switcher, the lock button, a
    /// swipe away): a relaunch must still know the message was seen.
    @Test func theSeenMarkerIsWrittenDownWhenTheAppStopsBeingActive() async throws {
        let suite = "chief-seen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ChiefPreferences(defaults: defaults)
        let backend = LiveReplyBackend()
        // Its own notification center: another test's session leaving the foreground is not this one's.
        let center = NotificationCenter()
        let session = ChiefSession(backend: backend, preferences: preferences, notifications: center)
        defer { session.store.stop() }
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        let id = try #require(session.conversationID)
        backend.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the message in the transcript") { session.store.messages.last?.id == "m1" }
        #expect(preferences.seenMessageID(id) == nil)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        try await waitUntil("the seen marker in the defaults") { preferences.seenMessageID(id) == "m1" }
    }
    #endif

    @Test func theOpenConversationTellsTheListAMomentLater() async throws {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        defer { session.store.stop() }
        session.listPublishDelay = .milliseconds(5)
        session.listPublishInterval = .milliseconds(5)
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        backend.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the list's newest message") { session.lastMessage?.id == "m1" }
        backend.continuation.yield(.message(message(2), eventSeq: 2))
        try await waitUntil("the list's next newest message") { session.lastMessage?.id == "m2" }
    }

    @Test func aConversationOffScreenTellsTheListAtOnce() async throws {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        defer { session.store.stop() }
        session.listPublishDelay = .seconds(600)
        session.listPublishInterval = .seconds(600)
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        backend.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the list's newest message") { session.lastMessage?.id == "m1" }
        #expect(session.unreadCount == session.store.unreadCount)
    }

    @Test func aStreamingReplyRedrawsTheListWhenTheRunStartsAndEndsOnly() async {
        let session = ChiefSession(backend: LiveReplyBackend())
        defer { session.store.stop() }
        let changes = ListChanges()
        changes.watch { _ = session.isWorking }
        let key = "conversation-1\u{0}agent_mux\u{0}run-7"
        session.acceptLive(ChiefLive(key: key, step: "talk:0", text: "a"))
        await changes.settle()
        #expect(changes.count == 1)
        #expect(session.isWorking)
        for length in 2...200 {
            session.acceptLive(ChiefLive(key: key, step: "talk:0", text: String(repeating: "a", count: length)))
        }
        await changes.settle()
        #expect(changes.count == 1, "the text of a streaming reply is not what the list reads")
        #expect(session.isWorking)
        session.acceptLive(nil)
        await changes.settle()
        #expect(changes.count == 2)
        #expect(!session.isWorking)
    }
}

/// Counts the writes to one defaults suite (its change notifications), on whatever thread
/// they are posted, and only while it lives. The center calls an observer on the posting
/// thread and matches a notification's object by its address: a counter that stayed in the
/// center after its test was called for a later suite's defaults made at that address, off
/// the main thread, and reading its count as on the main actor there trapped (signal 5, no
/// message, no test named: the whole Chief test process, 12 of 300 runs, 2026-12-12). So the
/// count sits behind a lock, the suite is held as long as the observer, and the observer
/// leaves with the counter.
private final class DefaultsWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var counted = 0
    private let defaults: UserDefaults
    private var token: (any NSObjectProtocol)?

    var count: Int { lock.withLock { counted } }

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in
            self?.add()
        }
    }

    deinit { token.map(NotificationCenter.default.removeObserver) }

    private func add() { lock.withLock { counted += 1 } }
}

/// Posts a suite's change notification from a thread that is not the main one, as a write to
/// it made there does.
private struct OffMainChange: @unchecked Sendable {
    let defaults: UserDefaults

    func post() async {
        await Task.detached {
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        }.value
    }
}

/// Counts changes to what it watches, as a SwiftUI view reading it would be drawn again
/// (re-armed after each).
@MainActor private final class ListChanges {
    var count = 0

    func watch(_ read: @escaping @MainActor () -> Void) {
        withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor in
                self?.count += 1
                self?.watch(read)
            }
        }
    }

    /// Lets the changes already made be counted.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}
