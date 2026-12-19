import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

/// The open chat's older pages kept on disk (Aziz, 2026-12-11: "fetch all pages ... and keep them
/// ready on disk so that the user has to wait for new pages less often"): what is kept is read
/// back as the Mac sent it, never read from the Mac twice, bounded, and gone when the log changes.
@Suite(.timeLimit(.minutes(3))) struct AgentChatPageCacheTests {
    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "agent-pages-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    static let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: "v1")

    /// Records `seqs`, each about `bytes` long.
    static func records(_ seqs: ClosedRange<Int>, bytes: Int = 100) -> [JSONValue] {
        seqs.map { .object(["seq": .number(Double($0)), "kind": .string("agent_message_chunk"),
                            "msg": .object(["text": .string(String(repeating: "x", count: bytes))])]) }
    }

    static func seqs(_ page: AgentChatPageCache.Page?) -> [Int] {
        (page?.records ?? []).compactMap { $0["seq"]?.numberValue.map { Int($0) } }
    }

    @Test func aPageReadsBackAndTheNextPlaceWalksDownToTheStart() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory)
        #expect(await cache.next("chat", version: Self.version, from: 100) == .fetch(before: 100))
        #expect(await cache.read("chat", version: Self.version, before: 100) == nil)

        #expect(await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true) > 0)
        #expect(await cache.next("chat", version: Self.version, from: 100) == .fetch(before: 80))
        let newest = await cache.read("chat", version: Self.version, before: 100)
        #expect(Self.seqs(newest) == Array(80...99))
        #expect(newest?.hasMore == true)

        #expect(await cache.write("chat", version: Self.version, before: 80, records: Self.records(1...79), hasMore: false) > 0)
        #expect(await cache.next("chat", version: Self.version, from: 100) == .whole)
        let oldest = await cache.read("chat", version: Self.version, before: 80)
        #expect(Self.seqs(oldest) == Array(1...79))
        #expect(oldest?.hasMore == false)
        #expect(await cache.pages("chat") == 2)
    }

    /// A relaunch: another cache on the same folder goes on where the last stopped.
    @Test func anotherRunGoesOnWhereTheLastStopped() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AgentChatPageCache(directory: directory)
        await first.write("chat", version: Self.version, before: 100, records: Self.records(60...99), hasMore: true)
        let second = AgentChatPageCache(directory: directory)
        #expect(await second.next("chat", version: Self.version, from: 100) == .fetch(before: 60))
        #expect(Self.seqs(await second.read("chat", version: Self.version, before: 100)) == Array(60...99))
        // A newer open (the chat grew): only what is above the kept pages is missing, then below them.
        #expect(await second.next("chat", version: Self.version, from: 140) == .fetch(before: 140))
        await second.write("chat", version: Self.version, before: 140, records: Self.records(100...139), hasMore: true)
        #expect(await second.next("chat", version: Self.version, from: 140) == .fetch(before: 60))
    }

    @Test func aPageOnDiskIsNotWrittenAgain() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory)
        let written = await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        #expect(written > 0)
        #expect(await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true) == 0)
        #expect(await cache.write("chat", version: Self.version, before: 90, records: Self.records(70...89), hasMore: true) == 0)
        #expect(await cache.bytes("chat") == written)
    }

    /// A page from the Mac that reaches into one on disk keeps only the records above it.
    @Test func aPageThatReachesIntoOneOnDiskKeepsOnlyWhatIsNew() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory)
        await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        await cache.write("chat", version: Self.version, before: 140, records: Self.records(90...139), hasMore: true)
        #expect(Self.seqs(await cache.read("chat", version: Self.version, before: 140)) == Array(100...139))
        #expect(Self.seqs(await cache.read("chat", version: Self.version, before: 100)) == Array(80...99))
        // A reader whose place is inside a page gets the records before it.
        #expect(Self.seqs(await cache.read("chat", version: Self.version, before: 120)) == Array(100...119))
    }

    /// The Mac said its log changed (`logStamp`), the tab holds another session, or the pages are
    /// asked for another way: what was kept is deleted, never shown.
    @Test func pagesOfAnotherLogAreDeleted() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory)
        for other in [ChatPagesVersion(sessionID: "s1", stamp: 1, shape: "v1"), ChatPagesVersion(sessionID: "s2", stamp: 0, shape: "v1"),
                      ChatPagesVersion(sessionID: "s1", stamp: 0, shape: "v2")] {
            await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
            #expect(await cache.read("chat", version: Self.version, before: 100) != nil)
            #expect(await cache.read("chat", version: other, before: 100) == nil)
            #expect(await cache.next("chat", version: other, from: 100) == .fetch(before: 100))
            #expect(await cache.bytes("chat") == 0)
            // And back: the old pages are gone for good.
            #expect(await cache.read("chat", version: Self.version, before: 100) == nil)
        }
    }

    /// iOS may delete a file in Caches: the page is then read from the Mac again.
    @Test func aPageWhoseFileIsGoneIsMissing() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory)
        await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        await cache.write("chat", version: Self.version, before: 80, records: Self.records(60...79), hasMore: true)
        try FileManager.default.removeItem(at: directory.appending(path: "chat/p-100.json"))
        #expect(await cache.read("chat", version: Self.version, before: 100) == nil)
        #expect(await cache.next("chat", version: Self.version, from: 100) == .fetch(before: 100))
        #expect(Self.seqs(await cache.read("chat", version: Self.version, before: 80)) == Array(60...79))
    }

    /// Past the cap, pages of the chats opened longest ago go first; opening a chat makes it the newest.
    @Test func theChatsOpenedLongestAgoAreDeletedFirst() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = AgentChatPageCache(directory: Self.folder())
        let page = await probe.write("probe", version: Self.version, before: 100, records: Self.records(80...99, bytes: 1000), hasMore: true)
        let cache = AgentChatPageCache(directory: directory, totalBytes: page * 2 + page / 2)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        for (index, chat) in ["old", "mid", "new"].enumerated() {
            let opened = day.addingTimeInterval(Double(index) * 60)
            await cache.write(chat, version: Self.version, before: 100, records: Self.records(80...99, bytes: 1000), hasMore: true, now: opened)
            await cache.write(chat, version: Self.version, before: 80, records: Self.records(60...79, bytes: 1000), hasMore: true, now: opened)
        }
        #expect(await cache.bytesOnDisk() == page * 6)
        await cache.trim()
        #expect(await cache.bytes("old") == 0)
        #expect(await cache.bytes("mid") == 0)
        #expect(await cache.bytes("new") == page * 2)
        #expect(Self.seqs(await cache.read("new", version: Self.version, before: 100)) == Array(80...99))
        // Opening a chat makes it the newest: "old", opened again, outlives "new".
        await cache.use("old", now: day.addingTimeInterval(600))
        await cache.write("old", version: Self.version, before: 100, records: Self.records(80...99, bytes: 1000), hasMore: true)
        await cache.release("old")
        #expect(await cache.bytes("old") == page)
        #expect(await cache.bytes("new") == page)
        await cache.use("mid", now: day.addingTimeInterval(700))
        await cache.write("mid", version: Self.version, before: 100, records: Self.records(80...99, bytes: 1000), hasMore: true)
        await cache.release("mid")
        #expect(await cache.bytes("new") == 0)
        #expect(await cache.bytes("old") == page)
        #expect(await cache.bytes("mid") == page)
    }

    /// Aziz, 2026-12-11: "when actively using the chat make the limit much higher, then they can be
    /// marked as erasable when the chat is no longer [active]". The open chat is never trimmed, may
    /// pass the cap of the chats not in use, and comes back under it when it closes.
    @Test func theOpenChatPassesTheCapAndIsTrimmedWhenItCloses() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = AgentChatPageCache(directory: Self.folder())
        let page = await probe.write("probe", version: Self.version, before: 1000, records: Self.records(980...999, bytes: 1000), hasMore: true)
        let cache = AgentChatPageCache(directory: directory, totalBytes: page * 2, openChatBytes: page * 5, freeBytes: { _ in nil })
        await cache.use("open")
        var before = 1000
        for _ in 0 ..< 4 {
            #expect(await cache.hasRoom("open"))
            await cache.write("open", version: Self.version, before: before, records: Self.records((before - 20)...(before - 1), bytes: 1000), hasMore: true)
            before -= 20
            await cache.trim()
        }
        // Twice the cap, and whole.
        #expect(await cache.bytes("open") == page * 4)
        #expect(await cache.pages("open") == 4)
        // Its own ceiling is much higher, and ends the reading ahead, not the chat.
        await cache.write("open", version: Self.version, before: before, records: Self.records((before - 20)...(before - 1), bytes: 1000), hasMore: true)
        #expect(await cache.hasRoom("open") == false)
        #expect(await cache.pages("open") == 5)

        await cache.release("open")
        #expect(await cache.bytes("open") == page * 2)
        // The newest pages are the ones left.
        #expect(Self.seqs(await cache.read("open", version: Self.version, before: 1000)) == Array(980...999))
        #expect(await cache.read("open", version: Self.version, before: 940) == nil)
    }

    /// The phone is short of free space: nothing more is kept, whatever the ceiling.
    @Test func noPageIsKeptBelowThePhonesFreeFloor() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let short = AgentChatPageCache(directory: directory, freeFloor: 2 << 30, freeBytes: { _ in 1 << 30 })
        #expect(await short.hasRoom("chat") == false)
        let roomy = AgentChatPageCache(directory: directory, freeFloor: 2 << 30, freeBytes: { _ in 8 << 30 })
        #expect(await roomy.hasRoom("chat"))
        let unknown = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        #expect(await unknown.hasRoom("chat"))
    }

    @Test func signOutDeletesEveryChat() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory)
        await cache.write("a", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        await cache.write("b", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        await cache.removeAll()
        #expect(await cache.bytesOnDisk() == 0)
        #expect(FileManager.default.fileExists(atPath: directory.path) == false)
        #expect(await cache.read("a", version: Self.version, before: 100) == nil)
    }

    /// A reader with no link takes kept pages as they are only when they are its own session's,
    /// in a shape this build asks for, under its own chat's key (account, Mac and tab). Asking
    /// deletes nothing.
    @Test func keptPagesAreTakenWithNoLinkOnlyAsTheirOwnSessionsAndShape() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        await cache.write("chat", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        #expect(await cache.keptVersion("chat", sessionID: "s1", shapes: ["v0", "v1"]) == Self.version)
        #expect(await cache.keptVersion("chat", sessionID: "another", shapes: ["v1"]) == nil)
        #expect(await cache.keptVersion("chat", sessionID: "s1", shapes: ["v2"]) == nil)
        #expect(await cache.keptVersion("another-chat", sessionID: "s1", shapes: ["v1"]) == nil)
        #expect(await cache.pages("chat") == 1)
        #expect(Self.seqs(await cache.read("chat", version: Self.version, before: 100)) == Array(80...99))
    }

    /// A chat whose log was rewritten keeps nothing: no page of it can be shown again, with or
    /// without a link. The other chats keep theirs.
    @Test func aRemovedChatKeepsNothing() async {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        await cache.write("moved", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        await cache.write("other", version: Self.version, before: 100, records: Self.records(80...99), hasMore: true)
        await cache.remove("moved")
        #expect(await cache.bytes("moved") == 0)
        #expect(await cache.keptVersion("moved", sessionID: "s1", shapes: ["v1"]) == nil)
        #expect(await cache.keptVersion("other", sessionID: "s1", shapes: ["v1"]) == Self.version)
        // A relaunch finds none either.
        let again = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        #expect(await again.keptVersion("moved", sessionID: "s1", shapes: ["v1"]) == nil)
        #expect(await again.pages("other") == 1)
    }

    /// The standard cache is in Caches (data the Mac sends again), not Application Support.
    @Test func theStandardCacheIsInCaches() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #expect(AgentChatPageCache.standard.directory.path.hasPrefix(caches.path))
        #expect(AgentChatPageCache.standard.totalBytes == 512 << 20)
        #expect(AgentChatPageCache.standard.openChatBytes == 4 << 30)
    }
}
