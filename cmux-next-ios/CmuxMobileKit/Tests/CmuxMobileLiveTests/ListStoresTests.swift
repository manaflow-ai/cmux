import CmuxConversationCore
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileFeed
import CmuxMobileListKit
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// Every list store's disk rule (cmux-next-ios/docs/infinite-lists.md, rule 7): the saved-chat stores
/// in Application Support hold their hard caps, and sign-out leaves every store empty, the shared
/// list cache included.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ListStoresTests {
    static func folder(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "liststores-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    static func messages(_ count: Int, bytes: Int, prefix: String = "m") -> [ConversationMessage] {
        (1...count).map { ConversationMessage(id: "\(prefix)\($0)", seq: $0, clientMessageID: nil, senderID: "lc",
                                              sentAt: Date(timeIntervalSince1970: Double($0)),
                                              text: String(repeating: "x", count: bytes)) }
    }

    /// Prompt records (each one starts a turn) of about `bytes` bytes each.
    static func records(_ count: Int, bytes: Int, from start: Int = 1) -> [JSONValue] {
        (start..<(start + count)).compactMap { seq in
            let text = String(repeating: "y", count: bytes)
            let json = #"{"kind":"user_message","seq":\#(seq),"msg":{"text":"\#(text)"}}"#
            return try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        }
    }

    // MARK: Application Support caps

    @Test func theShippedCapsAreTheRulesTable() {
        #expect(ConversationTranscriptCache.byteLimit == 256 << 20)
        #expect(ChiefSession.transcripts.byteLimit == 256 << 20)
        #expect(AgentTranscriptCache.standard.totalBytes == 48 << 20)
        #expect(AgentTranscriptCache.standard.recordLimit == 600)
        #expect(AgentTranscriptCache.standard.entryBytes == 512 * 1024)
    }

    /// The Chief history's cap is hard: even when the newest messages of every conversation do not fit,
    /// the database stays under it, the conversation written last keeping its newest messages.
    @Test func theChiefHistoryCapHoldsWhenTheNewestOfEveryConversationDoNotFit() async {
        let directory = Self.folder("chief")
        defer { try? FileManager.default.removeItem(at: directory) }
        let byteLimit = 256 * 1024
        let cache = ConversationTranscriptCache(directory: directory, limit: 200, byteLimit: byteLimit, writeDelay: .milliseconds(0))
        cache.activate(account: "acct")
        // Eight conversations of 200 messages of 2 KB: 3.2 MB of newest messages against a 256 KB cap.
        for index in 0..<8 {
            cache.save("c\(index)", info: nil, meID: "me", messages: Self.messages(200, bytes: 2_048, prefix: "c\(index)-"))
            cache.flush()
            #expect(await cache.storedBytes() <= byteLimit, "after conversation \(index)")
        }
        #expect(await cache.storedCount("c7") > 0)
        #expect(await cache.storedCount("c0") == 0)
        cache.removeAll()
    }

    /// The agent transcript cache keeps each chat within its record and byte limits, and every chat
    /// together within its total.
    @Test func theAgentTranscriptCapsHold() async {
        let directory = Self.folder("agents")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()
            .appending(path: "\(directory.lastPathComponent)-pairings.json")) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let total = 400 * 1024
        let cache = AgentTranscriptCache(directory: directory, recordLimit: 600, entryBytes: 64 * 1024, totalBytes: total,
                                         writeDelay: .milliseconds(0))
        for chat in 0..<20 {
            // 900 records of ~120 bytes: past the record limit and the entry's bytes.
            cache.save("acct|mac|t\(chat)", sessionID: "s\(chat)", earlier: false, records: Self.records(900, bytes: 120))
            cache.flush()
            #expect(await cache.storedBytes() <= total, "after chat \(chat)")
        }
        // Read back from disk, not this run's memory.
        let reopened = AgentTranscriptCache(directory: directory, recordLimit: 600, entryBytes: 64 * 1024, totalBytes: total,
                                            writeDelay: .milliseconds(0))
        let kept = await reopened.load("acct|mac|t19")
        #expect(kept != nil)
        #expect((kept?.records.count ?? .max) <= 600)
        #expect(kept?.earlier == true)
        let file = try? Data(contentsOf: reopened.file(for: "acct|mac|t19"))
        #expect((file?.count ?? .max) <= 64 * 1024)
        cache.removeAll()
    }

    // MARK: Sign-out

    /// Sign-out empties every list store: each quota of the shared list cache (a Feed spill's pages
    /// among them), the Chief history database and the agent transcript cache.
    @Test func signOutLeavesEveryStoreEmpty() async throws {
        let root = Self.folder("signout")
        defer { try? FileManager.default.removeItem(at: root) }
        let lists = ListDiskCache(directory: root.appending(path: "lists", directoryHint: .isDirectory))
        let chief = ConversationTranscriptCache(directory: root.appending(path: "chief", directoryHint: .isDirectory),
                                                writeDelay: .milliseconds(0))
        let agents = AgentTranscriptCache(directory: root.appending(path: "agents", directoryHint: .isDirectory),
                                          writeDelay: .milliseconds(0))
        let feed = FeedStore(items: [])

        // Something in every store.
        await Task.detached {
            for quota in ListDiskQuota.allCases { lists.write(Data(repeating: 7, count: 4_096), key: "k", quota: quota) }
        }.value
        let spill = RowSpill<FeedItem>.forThisRun("feed", scope: "acct", quota: .feed, cache: lists, pageSize: 2)
        spill.push([Self.item("a"), Self.item("b")])
        spill.flush()
        chief.activate(account: "acct")
        chief.save("chief", info: nil, meID: "me", messages: Self.messages(20, bytes: 100))
        chief.flush()
        agents.save("acct|mac|t1", sessionID: "s1", earlier: false, records: Self.records(10, bytes: 50))
        agents.flush()
        #expect(lists.usage().quotas.allSatisfy { $0.entries > 0 })
        #expect(await chief.storedBytes() > 0)
        #expect(await agents.storedBytes() > 0)

        let snapshots = LiveSnapshotStore(directory: root.appending(path: "snapshots"))
        let suite = "liststores-signout-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AccountSignOut(snapshots: snapshots, feedStore: feed,
                       feedArchive: { FeedArchive(url: root.appending(path: "feed-\($0).json")) },
                       readMarks: { FeedReadMarks(url: root.appending(path: "read-\($0).json")) },
                       preferences: AccountPreferences(defaults: defaults),
                       discardChiefTranscripts: { chief.removeAll() },
                       discardKeptChats: { agents.removeAll() },
                       listCache: lists)
            .signedOut(userID: "acct", session: nil)

        await lists.settle()
        chief.flush()
        agents.flush()
        #expect(lists.usage().totalBytes == 0)
        #expect(ListStorageReport.directoryBytes(lists.directory) == 0)
        #expect(await spill.pop().isEmpty)
        #expect(await chief.storedBytes() == 0)
        #expect(!FileManager.default.fileExists(atPath: chief.directory.path(percentEncoded: false)))
        #expect(await agents.storedBytes() == 0)
        // The spill began before the sign-out: what it is handed after is not kept.
        spill.push([Self.item("c"), Self.item("d")])
        spill.flush()
        #expect(lists.usage().totalBytes == 0)
    }

    /// The report Settings › Developer shows: every quota, then the saved-chat stores, each against its cap.
    @Test func theReportListsEveryStoreAgainstItsCap() async {
        let root = Self.folder("report")
        defer { try? FileManager.default.removeItem(at: root) }
        let lists = ListDiskCache(directory: root)
        let report = ListStorageReport(cache: lists, saved: [
            .init(store: .chiefHistory, capBytes: 256 << 20) { 1_000 },
            .init(store: .agentTranscripts, capBytes: 48 << 20) { 2_000 },
        ])
        let rows = await report.measure()
        #expect(rows.map(\.store) == ListDiskQuota.allCases.map { ListStorageReport.Store.shared($0) } + [.chiefHistory, .agentTranscripts])
        #expect(rows.first { $0.store == .shared(.chiefTranscripts) }?.capBytes == 64 << 20)
        #expect(rows.first { $0.store == .agentTranscripts }?.bytes == 2_000)
    }

    static func item(_ id: String) -> FeedItem {
        FeedItem(id: id, kind: .finished, workspaceID: "w", tabID: "t", agentName: "Claude", harness: "claude",
                 workspaceTitle: "w", markdown: "done", quote: nil, createdAt: Date())
    }
}
