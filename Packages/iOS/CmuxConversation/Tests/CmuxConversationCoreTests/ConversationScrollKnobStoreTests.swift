import Foundation
import SQLite3
import Testing
@testable import CmuxConversationCore

/// What a transcript measured for its scroll indicator is kept beside the conversation's
/// history (`scroll_knob`, schema 2), so after a relaunch the indicator weighs the messages
/// the phone holds as it did before: per account, per conversation, gone with the history it
/// was measured for.
@MainActor
@Suite(.serialized) struct ConversationScrollKnobStoreTests {
    static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "knob-\(UUID().uuidString)")
    }

    static let measured = ConversationStoredScrollKnob(layout: "390x17", base: 4_301, estimate: 83.25,
                                                       heights: [44, .nan, 120.5, 61, .nan, 300])

    /// Reads until the write, made off the caller's thread, is stored.
    static func stored(_ cache: ConversationTranscriptCache, _ key: String) async throws -> ConversationStoredScrollKnob? {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let knob = await cache.scrollKnob(key), !knob.heights.isEmpty { return knob }
            try await Task.sleep(for: .milliseconds(5))
        }
        return await cache.scrollKnob(key)
    }

    @Test func whatWasMeasuredComesBackAsItWasStored() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        cache.activate(account: "user_a")
        cache.saveScrollKnob("cloud:c1", Self.measured)
        let read = try #require(try await Self.stored(cache, "cloud:c1"))
        // Message numbers never measured stay unmeasured (NaN), not zero.
        #expect(read == Self.measured)
        #expect(read.heights[1].isNaN && read.heights[4].isNaN)
        #expect(read.range == nil)
    }

    @Test func aRelaunchReadsItWithHowFarBackTheHistoryGoes() async throws {
        let directory = Self.directory()
        let first = ConversationTranscriptCache(directory: directory)
        first.activate(account: "user_a")
        let backend = ScriptedBackend(total: 700)
        _ = try await first.sync("cloud:c1", pageSize: 100) { try await backend.history(beforeSeq: $0, limit: $1) }
        first.saveScrollKnob("cloud:c1", Self.measured)
        _ = try await Self.stored(first, "cloud:c1")
        first.flush()

        let relaunched = ConversationTranscriptCache(directory: directory)
        defer { relaunched.removeAll() }
        relaunched.activate(account: "user_a")
        let read = try #require(await relaunched.scrollKnob("cloud:c1"))
        var expected = Self.measured
        expected.range = ConversationHistoryRange(oldestSeq: 1, newestSeq: 700, complete: true)
        #expect(read == expected)
    }

    /// History the phone holds with nothing measured yet (a background sync, an older build):
    /// the indicator still learns how far back it goes.
    @Test func historyWithNothingMeasuredGivesItsRange() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        cache.activate(account: "user_a")
        let backend = ScriptedBackend(total: 320)
        _ = try await cache.sync("cloud:c1", pageSize: 100) { try await backend.history(beforeSeq: $0, limit: $1) }
        let read = try #require(await cache.scrollKnob("cloud:c1"))
        #expect(read.heights.isEmpty)
        #expect(read.range == ConversationHistoryRange(oldestSeq: 1, newestSeq: 320, complete: true))
        #expect(await cache.scrollKnob("cloud:other") == nil)
    }

    @Test func theLastWriteWinsAndConversationsKeepTheirOwn() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        cache.activate(account: "user_a")
        cache.saveScrollKnob("cloud:c1", Self.measured)
        _ = try await Self.stored(cache, "cloud:c1")
        var later = Self.measured
        later.layout = "430x23"
        later.base = 12
        later.heights = [70, 71]
        cache.saveScrollKnob("cloud:c1", later)
        cache.saveScrollKnob("cloud:c2", Self.measured)
        _ = try await Self.stored(cache, "cloud:c2")
        #expect(await cache.scrollKnob("cloud:c1") == later)
        #expect(await cache.scrollKnob("cloud:c2") == Self.measured)
    }

    @Test func anotherAccountReadsNothingOfIt() async throws {
        let directory = Self.directory()
        let cache = ConversationTranscriptCache(directory: directory)
        defer { cache.removeAll() }
        cache.activate(account: "user_a")
        cache.saveScrollKnob("cloud:c1", Self.measured)
        _ = try await Self.stored(cache, "cloud:c1")
        cache.activate(account: "user_b")
        #expect(await cache.scrollKnob("cloud:c1") == nil)
        cache.activate(account: "user_a")
        #expect(await cache.scrollKnob("cloud:c1") == Self.measured)
    }

    /// The server's history was reset: the heights were measured for messages that are gone.
    @Test func forgettingAConversationForgetsWhatWasMeasured() throws {
        let directory = Self.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try ConversationHistoryDatabase(url: directory.appending(path: "history.sqlite"))
        try database.writeScrollKnob("cloud:c1", Self.measured)
        try database.writeScrollKnob("cloud:c2", Self.measured)
        #expect(try database.scrollKnob("cloud:c1") == Self.measured)
        try database.forget("cloud:c1")
        #expect(try database.scrollKnob("cloud:c1") == nil)
        #expect(try database.scrollKnob("cloud:c2") == Self.measured)
    }

    /// A database written by the build before this one (schema 1, no `scroll_knob`) gains the
    /// table and keeps its history.
    @Test func anOlderDatabaseGainsTheTable() throws {
        let directory = Self.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "history.sqlite")
        do {
            _ = try ConversationHistoryDatabase(url: url)
        }
        var raw: OpaquePointer?
        try #require(sqlite3_open(url.path(percentEncoded: false), &raw) == SQLITE_OK)
        #expect(sqlite3_exec(raw, "DROP TABLE scroll_knob; PRAGMA user_version = 1;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(raw)
        let database = try ConversationHistoryDatabase(url: url)
        #expect(try database.scrollKnob("cloud:c1") == nil)
        try database.writeScrollKnob("cloud:c1", Self.measured)
        #expect(try database.scrollKnob("cloud:c1") == Self.measured)
    }

    /// A file a newer build wrote need not have this build's table (a cache): nothing is read
    /// or kept, and forgetting a conversation still forgets its messages. It threw "no such
    /// table" from all three, and from `forget` that left a reset conversation's rows stored.
    @Test func aNewerBuildsFileWithoutTheTableStillWorks() throws {
        let directory = Self.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "history.sqlite")
        do {
            _ = try ConversationHistoryDatabase(url: url)
        }
        var raw: OpaquePointer?
        try #require(sqlite3_open(url.path(percentEncoded: false), &raw) == SQLITE_OK)
        let newer = ConversationHistoryDatabase.schemaVersion + 1
        #expect(sqlite3_exec(raw, "DROP TABLE scroll_knob; PRAGMA user_version = \(newer);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(raw)
        let database = try ConversationHistoryDatabase(url: url)
        #expect(try database.scrollKnob("cloud:c1") == nil)
        try database.writeScrollKnob("cloud:c1", Self.measured)
        #expect(try database.scrollKnob("cloud:c1") == nil)
        try database.forget("cloud:c1")
        #expect(try database.count("cloud:c1") == 0)
    }
}
