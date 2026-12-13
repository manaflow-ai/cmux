import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileChief

/// Aziz, 2026-12-13: with no connection to the Mac, Chief shows what the phone keeps of the
/// conversation, and "if nothing on disks exists show a pretty looking content unavailable banner
/// indicating the connection isnt there". ``ChiefSession/notConnected`` is that state: set only
/// when nothing is kept, nothing shows in the transcript, no link is opening and nothing else
/// explains the missing Chief. Before, such a conversation showed its first-load spinner without end.
@MainActor
@Suite struct ChiefNotConnectedTests {
    static func cache() -> ConversationTranscriptCache {
        ConversationTranscriptCache(directory: FileManager.default.temporaryDirectory
            .appending(path: "chief-not-connected-\(UUID().uuidString)"))
    }

    /// A Chief with no link whose Mac is `mac`, as a launch without the Mac leaves it.
    static func offline(_ cache: ConversationTranscriptCache, mac: String? = "mac-A", name: String? = "Studio") -> ChiefSession {
        let session = ChiefSession(backend: ChiefOfflineBackend(waitsForLink: true), transcripts: cache)
        session.macName = name
        session.macID = mac
        return session
    }

    @Test func nothingKeptAndNoLinkSaysNotConnected() async throws {
        let cache = Self.cache()
        defer { cache.removeAll() }
        let session = Self.offline(cache)
        defer { session.store.stop() }
        // The phone's history of this Chief is read off the main thread: until that look ends,
        // nothing is said (the kept messages may be about to show).
        #expect(!session.store.hasCheckedKeptTranscript)
        #expect(session.notConnected == nil)
        var changes: [ConversationStoreChange] = []
        session.store.onChange = { changes.append($0) }
        try await waitUntil("the look for kept history") { session.store.hasCheckedKeptTranscript }
        #expect(session.notConnected == ChiefNotConnected(macName: "Studio"))
        // The screen hears that the look ended with nothing (the store tells its observers; the
        // exact changes are ConversationKeptTranscriptCheckedTests').
        #expect(changes.contains(.connection))
        #expect(session.notConnected?.title == "Not Connected to Studio")

        // A link is opening: the conversation waits for it with its spinner.
        session.isLinkOpening = true
        #expect(session.notConnected == nil)
        session.isLinkOpening = false
        #expect(session.notConnected != nil)

        // Something else says why Chief is missing on a linked Mac (the screen's toast).
        session.status = "Chief is not started on this Mac"
        #expect(session.notConnected == nil)
        session.status = nil
        #expect(session.notConnected != nil)

        // Try Again (the state's one action) asks the coordinator to dial again: the spinner shows
        // while that try runs, and the state is back when it ended without a link.
        #expect(!session.canRetryConnecting)
        var tries = 0
        session.reconnect = { tries += 1 }
        #expect(session.canRetryConnecting)
        session.retryConnecting()
        #expect(tries == 1)
        #expect(session.isReconnecting)
        #expect(session.notConnected == nil)
        session.endReconnect()
        #expect(session.notConnected == ChiefNotConnected(macName: "Studio"))
        #expect(session.notConnected?.tryAgainTitle == "Try Again")

        // The phone never met this Chief, so it knows no sender for a message: Send keeps the
        // draft and says "Not sent" (the screen's own alert), and the state stays.
        #expect(!session.acceptsSendsNow)
    }

    @Test func aMacWithNoNameReadsYourMac() async throws {
        let cache = Self.cache()
        defer { cache.removeAll() }
        let session = Self.offline(cache, name: nil)
        defer { session.store.stop() }
        try await waitUntil("the look for kept history") { session.store.hasCheckedKeptTranscript }
        #expect(session.notConnected == ChiefNotConnected(macName: nil))
        #expect(session.notConnected?.title == "Not Connected to Your Mac")
        #expect(ChiefNotConnected(macName: "").title == "Not Connected to Your Mac")
    }

    /// The phone keeps the conversation: it shows, and nothing says "not connected".
    @Test func keptMessagesShowInstead() async throws {
        let cache = Self.cache()
        defer { cache.removeAll() }
        let first = ChiefSession(backend: ChiefOfflineBackend(), transcripts: cache)
        first.macID = "mac-A"
        first.use(ChiefMockBackend(sleep: { _ in }))
        try await waitUntil("Mac A's Chief to load") { first.store.hasLoadedNewest && !first.store.messages.isEmpty }
        let seen = first.store.messages.compactMap(\.seq)
        // The link drops: the same Chief, offline, with its messages.
        first.use(ChiefOfflineBackend(waitsForLink: true))
        defer { first.store.stop() }
        #expect(first.store.messages.compactMap(\.seq) == seen)
        #expect(first.store.hasCheckedKeptTranscript)
        #expect(first.notConnected == nil)

        // A relaunch without the Mac reads them from the disk.
        cache.flush()
        let relaunched = ConversationTranscriptCache(directory: cache.directory)
        let again = Self.offline(relaunched)
        defer { again.store.stop() }
        #expect(again.notConnected == nil)
        try await waitUntil("the kept messages from the disk") { again.store.hasCheckedKeptTranscript }
        #expect(again.store.messages.compactMap(\.seq) == seen)
        #expect(again.notConnected == nil)
    }

    /// Chief belongs to no Mac yet (no Mac on the team, signed out): nothing names what the
    /// phone would keep, and the screen's own toast says what to do. A Chief that is connected
    /// never says it.
    @Test func aChiefWithNoMacOrWithALinkSaysNothing() async throws {
        let cache = Self.cache()
        defer { cache.removeAll() }
        let nameless = Self.offline(cache, mac: nil)
        defer { nameless.store.stop() }
        #expect(!nameless.store.hasCheckedKeptTranscript)
        #expect(nameless.notConnected == nil)

        let live = ChiefSession(backend: ChiefOfflineBackend(), transcripts: cache)
        live.macID = "mac-B"
        live.use(ChiefMockBackend(sleep: { _ in }, quiet: true))
        defer { live.store.stop() }
        try await waitUntil("the empty Chief to load") { live.store.hasLoadedNewest }
        #expect(live.notConnected == nil)
    }
}
