#if canImport(CmuxMobileLinkFFI)  // The change sets are merged in Rust: the phone's library, not linked on the kit's macOS host.
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A phone read the Mac's whole `list-personal` reply again after every `personal-changed`: while a
/// Mac with 1,204 workspaces added 100, 100 whole replies, 3.48 MB (2026-12-14), for 100 new rows.
///
/// With a Mac that says what changed (`personal-deltas-v1`: `personal-changed` carries the rows
/// removed, the rows placed after the row before them, and the revision it follows), the list
/// patches the reply it holds and reads nothing. It reads the reply whole whenever the event does
/// not follow what it holds, carries no change set, or leaves the rows in another order than the
/// Mac's: the list always ends with what a fresh read answers.
///
/// The events here are in the daemon's own shape (cmux-tui-core `server/personal_follow.rs`,
/// cmux-layout-reducer `personal_rows.rs`).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PersonalRowsFollowTests {
    static let capabilities = [ArrangementReads.personalKnownCapability, ArrangementReads.personalDeltasCapability]

    /// A `list-personal` reply: the workspaces in `order`.
    static func personal(_ order: [String], revision: Int) -> String {
        SidebarDocumentFollowTests.personal(order, revision: revision)
    }

    /// The daemon's digest of an order (`personal_rows::order_digest`): FNV-1a 64 over each row's
    /// session and key, each ended by a byte no id holds.
    static func digest(_ order: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for workspace in order {
            for byte in Array("r".utf8) + [0x1f] + Array("w\(workspace)".utf8) + [0x1e] {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    static func key(_ workspace: String) -> String { #"{"session_id":"r","workspace_key":"w\#(workspace)"}"# }

    /// The daemon's event for the step `from` -> `to` that ends in `order`: `placed` rows, each
    /// after the row named (nil: first), and the rows `removed`.
    static func changed(from: Int, to: Int, placed: [(String, after: String?)] = [], removed: [String] = [],
                        order: [String], digest: String? = nil) -> String {
        let rows = placed.map { #"{"after":\#($0.after.map(key) ?? "null"),"row":{"group":null,"session_id":"r","workspace_key":"w\#($0.0)"}}"# }
        return #"{"event":"personal-changed","personal_revision":\#(to),"previous_revision":\#(from),"workspaces":{"count":\#(order.count),"order":"\#(digest ?? Self.digest(order))","placed":["#
            + rows.joined(separator: ",") + #"],"removed":["# + removed.map(key).joined(separator: ",") + "]}}"
    }

    /// A list bound to a Mac that sends change sets and keeps no sidebar document: the list draws
    /// the order of `list-personal`.
    func bound() async throws -> (sync: WorkspaceSync, channel: ReplayDaemonChannel, updates: AsyncStream<DaemonTree>,
                                  end: AsyncStream<DaemonTree>.Continuation) {
        let channel = ReplayDaemonChannel(snapshotBody: WorkspaceMacOrderTests.four, capabilities: Self.capabilities,
                                          personalBody: Self.personal(["1", "2", "3", "4"], revision: 1))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(WorkspaceMacOrderTests.drawn(try #require(sync.tree)) == ["w1", "w2", "w3", "w4"])
        let (updates, continuation) = AsyncStream<DaemonTree>.makeStream()
        sync.onTree = { continuation.yield($0) }
        sync.onRows = { tree, _, _ in continuation.yield(tree) }
        return (sync, channel, updates, continuation)
    }

    /// What a phone that read the reply again would hold.
    static func fresh(_ personal: String) -> SidebarArrangement {
        WorkspaceSync.arrangement(personal: Data(personal.utf8), layout: nil, document: nil)
    }

    /// The rows `sync` holds, by key in order: what the list is drawn from.
    static func held(_ sync: WorkspaceSync) -> [String]? {
        sync.arrangement?.rows?.sorted { $0.index < $1.index }.map(\.key)
    }

    /// The event is a change set only when it says which revision it follows.
    @Test func anEventThatNamesTheRevisionBeforeItIsAChangeSet() {
        let plain = Data(#"{"event":"personal-changed","personal_revision":2}"#.utf8)
        #expect(DaemonEvent.parse(plain) == .treeChanged)
        let follows = Data(Self.changed(from: 1, to: 2, placed: [("4", after: nil)], order: ["4", "1", "2", "3"]).utf8)
        #expect(DaemonEvent.parse(follows) == .personalRows(follows))
        #expect(ArrangementReads.capabilities(UserDefaults(suiteName: "personal-rows-\(UUID().uuidString)")!)
            .contains(ArrangementReads.personalDeltasCapability))
    }

    /// A row moved on the Mac reaches the list as the row and the row before it: `list-personal` is
    /// not read again, and the arrangement is the one a fresh reply gives.
    @Test func aMoveOnTheMacArrivesAsItsRow() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let personalReads = channel.listPersonalRequests

        // The Mac moves four to the top.
        let moved = Self.personal(["4", "1", "2", "3"], revision: 2)
        channel.replacePersonal(moved)
        channel.emit(Self.changed(from: 1, to: 2, placed: [("4", after: nil)], order: ["4", "1", "2", "3"]))
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w2", "w3"] }
        _ = try await sync.listNow()

        #expect(sync.personalEventsMerged == 1)
        #expect(channel.listPersonalRequests == personalReads, "list-personal was read again")
        #expect(sync.arrangement == Self.fresh(moved), "not what a fresh read answers")
        #expect(Self.held(sync) == ["w4", "w1", "w2", "w3"])

        // Then two goes after three, and one closes: both in place, by the row before.
        let second = Self.personal(["4", "3", "2"], revision: 4)
        channel.replacePersonal(second)
        channel.emitBatch([Self.changed(from: 2, to: 3, placed: [("2", after: "3")], order: ["4", "1", "3", "2"]),
                           Self.changed(from: 3, to: 4, removed: ["1"], order: ["4", "3", "2"])])
        try await merged(sync, 3)
        _ = try await sync.listNow()
        #expect(channel.listPersonalRequests == personalReads, "list-personal was read again")
        #expect(sync.arrangement == Self.fresh(second), "not what a fresh read answers")
        #expect(Self.held(sync) == ["w4", "w3", "w2"])

        // A later coarse change asks with the revision the rows brought it to: answered `unchanged`.
        let unchanged = channel.unchangedPersonalReplies
        sync.handle(.treeChanged)
        try await asked(channel, after: personalReads)
        _ = try await sync.listNow()
        #expect(channel.unchangedPersonalReplies == unchanged + (channel.listPersonalRequests - personalReads), "a read was answered whole")
        #expect(sync.arrangement == Self.fresh(second))
        await sync.unbind()
    }

    /// An event that skips a revision (one was lost) is not applied: the reply is read whole once,
    /// the list is the Mac's, and the next event applies in place again.
    @Test func anEventThatSkipsARevisionReadsTheReplyOnce() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let personalReads = channel.listPersonalRequests

        // Revision 2 (two moved to the end) never arrives; 3 moves four to the top.
        var personal = Self.personal(["4", "1", "3", "2"], revision: 3)
        channel.replacePersonal(personal)
        channel.emit(Self.changed(from: 2, to: 3, placed: [("4", after: nil)], order: ["4", "1", "3", "2"]))
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w3", "w2"] }
        _ = try await sync.listNow()
        #expect(sync.personalEventsMerged == 0, "an event that skips a revision was applied")
        #expect(channel.listPersonalRequests == personalReads + 1, "a gap is one whole read")
        #expect(channel.unchangedPersonalReplies == 0)
        #expect(sync.arrangement == Self.fresh(personal))

        // The next event follows the reply read: in place.
        personal = Self.personal(["1", "3", "2", "4"], revision: 4)
        channel.replacePersonal(personal)
        channel.emit(Self.changed(from: 3, to: 4, placed: [("4", after: "2")], order: ["1", "3", "2", "4"]))
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w1", "w3", "w2", "w4"] }
        _ = try await sync.listNow()
        #expect(sync.personalEventsMerged == 1)
        #expect(channel.listPersonalRequests == personalReads + 1)
        #expect(sync.arrangement == Self.fresh(personal))
        await sync.unbind()
    }

    /// A change the Mac sends no rows for (a group, a profile, a pin) is read whole, as before.
    @Test func anEventWithoutAChangeSetReadsTheReply() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let personalReads = channel.listPersonalRequests

        let personal = Self.personal(["2", "1", "3", "4"], revision: 2)
        channel.replacePersonal(personal)
        channel.emit(#"{"event":"personal-changed","personal_revision":2,"previous_revision":1}"#)
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w2", "w1", "w3", "w4"] }
        _ = try await sync.listNow()
        #expect(sync.personalEventsMerged == 0)
        #expect(channel.listPersonalRequests == personalReads + 1)
        #expect(channel.unchangedPersonalReplies == 0)
        #expect(sync.arrangement == Self.fresh(personal))
        await sync.unbind()
    }

    /// Rows that would not end in the Mac's order (its digest says another) are not shown: the
    /// reply is read whole.
    @Test func rowsThatDoNotEndInTheMacsOrderReadTheReply() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let personalReads = channel.listPersonalRequests

        // The Mac holds 3, 4, 1, 2; the event places only four, and names the Mac's order.
        let personal = Self.personal(["3", "4", "1", "2"], revision: 2)
        channel.replacePersonal(personal)
        channel.emit(Self.changed(from: 1, to: 2, placed: [("4", after: nil)], order: ["4", "1", "2", "3"],
                                  digest: Self.digest(["3", "4", "1", "2"])))
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w3", "w4", "w1", "w2"] }
        _ = try await sync.listNow()
        #expect(sync.personalEventsMerged == 0, "rows that end in another order were shown")
        #expect(channel.listPersonalRequests == personalReads + 1)
        #expect(sync.arrangement == Self.fresh(personal))
        await sync.unbind()
    }

    /// An event at or below the revision held (the read already had it) changes nothing and reads nothing.
    @Test func anEventTheReplyAlreadyHasChangesNothing() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let personalReads = channel.listPersonalRequests
        let before = try #require(sync.arrangement)

        let moved = Self.personal(["4", "1", "2", "3"], revision: 2)
        channel.replacePersonal(moved)
        // The first is the change the reply held was read after; the second follows it.
        channel.emitBatch([Self.changed(from: 0, to: 1, placed: [("2", after: nil)], order: ["2", "1", "3", "4"]),
                           Self.changed(from: 1, to: 2, placed: [("4", after: nil)], order: ["4", "1", "2", "3"])])
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w2", "w3"] }
        _ = try await sync.listNow()
        #expect(before != sync.arrangement)
        #expect(sync.personalEventsMerged == 1, "the event the reply already had was applied")
        #expect(channel.listPersonalRequests == personalReads, "list-personal was read again")
        #expect(sync.arrangement == Self.fresh(moved))
        await sync.unbind()
    }

    /// An older Mac's event (no revision before it) reads the reply, as before.
    @Test func anOlderMacsEventReadsTheReply() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let personalReads = channel.listPersonalRequests

        let personal = Self.personal(["4", "1", "2", "3"], revision: 2)
        channel.replacePersonal(personal)
        channel.emit(#"{"event":"personal-changed","personal_revision":2}"#)
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w2", "w3"] }
        _ = try await sync.listNow()
        #expect(sync.personalEventsMerged == 0)
        #expect(channel.listPersonalRequests > personalReads)
        #expect(sync.arrangement == Self.fresh(personal))
        await sync.unbind()
    }

    /// Waits until `sync` merged `count` change sets.
    /// What the Mac app's New Workspace sends a phone, as captured from the tagged Mac app on a
    /// fleet pair (step e51057bd4614b1b04f92e28e, 2026-12-15, 28 adds, the same every time):
    /// `personal-changed` N -> N+1 with its change set, `sidebar-doc-changed`, `workspace-added`,
    /// `tree-changed`, the terminal's events, `sidebar-doc-changed`, `personal-changed` N+1 -> N+3
    /// with its change set. The phone read `list-personal` whole twice for each add: once for the
    /// coarse `tree-changed`, which found the Mac between the two personal events (revision N+2,
    /// so not `unchanged`), and once more because the second event then did not follow the reply
    /// that read had brought (`personal_revision_behind`). 56 whole reads for 28 adds there; 38
    /// per 100 adds over a slow link on the pair with 1,215 workspaces (reads run together).
    ///
    /// A list that follows both the personal rows and the document is told every change of the
    /// arrangement by those two events, so a coarse event reads nothing.
    @Test func aWorkspaceTheMacAppAddsReadsNothingWhole() async throws {
        let capabilities = [ArrangementReads.documentDeltasCapability, ArrangementReads.personalKnownCapability,
                            ArrangementReads.personalDeltasCapability]
        var order = ["1", "2", "3", "4"]
        var rows = [("1", "a"), ("2", "b"), ("3", "c"), ("4", "d")]
        let channel = ReplayDaemonChannel(snapshotBody: WorkspaceMacOrderTests.four, capabilities: capabilities,
                                          personalBody: Self.personal(order, revision: 1),
                                          documentBody: SidebarDocumentFollowTests.document(rows, revision: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        // The check after the burst settles is its own test (below): not during these adds.
        sync.arrangementSettleDelay = .seconds(600)
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        defer { channel.finish() }
        let personalReads = channel.listPersonalRequests, documentReads = channel.sidebarDocumentRequests
        let readsBefore = sync.readReasons.reads.count

        var revision = 1, document = 5
        for (add, name) in ["5", "6", "7"].enumerated() {
            // The app makes the row first in the list, then places it at the bottom (New Workspace at Bottom).
            let first = [name] + order, last = order + [name]
            // The Mac is between its two personal commits when the phone's read for `tree-changed` lands.
            channel.replacePersonal(Self.personal(last, revision: revision + 2))
            channel.replaceDocument(SidebarDocumentFollowTests.document(rows + [(name, "y\(add)")], revision: document + 1))
            channel.emitBatch([Self.changed(from: revision, to: revision + 1, placed: [(name, after: nil)], order: first),
                               SidebarDocumentFollowTests.changed(from: document, to: document + 1, [(name, "y\(add)")]),
                               #"{"event":"tree-changed"}"#])
            try await merged(sync, add * 2 + 1)
            await sync.waitForUpdates()
            rows.append((name, "z\(add)"))
            order = last
            channel.replacePersonal(Self.personal(order, revision: revision + 3))
            channel.replaceDocument(SidebarDocumentFollowTests.document(rows, revision: document + 2))
            channel.emitBatch([SidebarDocumentFollowTests.changed(from: document + 1, to: document + 2, [(name, "z\(add)")]),
                               Self.changed(from: revision + 1, to: revision + 3, placed: [(name, after: order[order.count - 2])], order: order)])
            try await merged(sync, add * 2 + 2)
            await sync.waitForUpdates()
            revision += 3
            document += 2
        }
        _ = try await sync.listNow()

        let whole = sync.readReasons.reads.dropFirst(readsBefore).filter(\.whole)
        #expect(whole.isEmpty, "list-personal read whole for \(whole.map(\.causes))")
        #expect(channel.listPersonalRequests - channel.unchangedPersonalReplies == personalReads, "list-personal was read whole again")
        #expect(channel.sidebarDocumentRequests == documentReads, "the document was read whole again")
        #expect(sync.personalEventsMerged == 6)
        #expect(Self.held(sync) == order.map { "w" + $0 })
        #expect(sync.arrangement == SidebarDocumentFollowTests.fresh(personal: Self.personal(order, revision: revision),
                                                                    document: SidebarDocumentFollowTests.document(rows, revision: document)),
                "not what fresh replies answer")
        await sync.unbind()
    }

    /// The backstop of the test above. A coarse event reads nothing on a line that follows both
    /// replies, because the Mac sends each change of them. Should the Mac change its personal state
    /// and send no `personal-changed` for it (no such path is known), the phone must not keep the
    /// old order: once the stream is quiet the list asks with the revision it holds, and ends
    /// with what a cold read answers. A Mac that did not change answers `unchanged`.
    @Test func afterACoarseEventSettlesTheListIsWhatAColdReadAnswers() async throws {
        let capabilities = [ArrangementReads.documentDeltasCapability, ArrangementReads.personalKnownCapability,
                            ArrangementReads.personalDeltasCapability]
        let rows = [("1", "a"), ("2", "b"), ("3", "c"), ("4", "d")]
        let document = SidebarDocumentFollowTests.document(rows, revision: 5)
        let channel = ReplayDaemonChannel(snapshotBody: WorkspaceMacOrderTests.four, capabilities: capabilities,
                                          personalBody: Self.personal(["1", "2", "3", "4"], revision: 1), documentBody: document)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        sync.arrangementSettleDelay = .milliseconds(60)
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        defer { channel.finish() }
        let personalReads = channel.listPersonalRequests, documentReads = channel.sidebarDocumentRequests

        // Nothing changed on the Mac: the check costs one `unchanged` answer.
        channel.emit(#"{"event":"tree-changed"}"#)
        try await asked(channel, after: personalReads)
        await sync.waitForUpdates()
        #expect(channel.listPersonalRequests == personalReads + 1)
        #expect(channel.unchangedPersonalReplies == 1, "a Mac that did not change was read whole")

        // The Mac's personal order changes and no `personal-changed` says so; only a coarse event comes.
        let silent = Self.personal(["4", "3", "2", "1"], revision: 2)
        channel.replacePersonal(silent)
        channel.emit(#"{"event":"layout-changed","screen":1}"#)
        try await asked(channel, after: personalReads + 1)
        var waited = 0
        while Self.held(sync) != ["w4", "w3", "w2", "w1"], waited < 250 {
            try await Task.sleep(for: .milliseconds(20)) // test: bounded wait for the settle check's read to be drawn
            waited += 1
        }
        #expect(Self.held(sync) == ["w4", "w3", "w2", "w1"], "the list kept an order the Mac no longer has")
        #expect(sync.arrangement == SidebarDocumentFollowTests.fresh(personal: silent, document: document), "not what a cold read answers")
        #expect(channel.sidebarDocumentRequests == documentReads, "the document was read whole for the check")
        #expect(sync.readReasons.reads.last?.causes["settle_check"] == 1)

        // The reply that read brought is followed again: the next change arrives as its rows.
        let next = Self.personal(["3", "4", "2", "1"], revision: 3)
        channel.replacePersonal(next)
        let reads = channel.listPersonalRequests
        channel.emit(Self.changed(from: 2, to: 3, placed: [("3", after: nil)], order: ["3", "4", "2", "1"]))
        try await merged(sync, 1)
        #expect(channel.listPersonalRequests == reads)
        #expect(Self.held(sync) == ["w3", "w4", "w2", "w1"])
        await sync.unbind()
    }

    private func merged(_ sync: WorkspaceSync, _ count: Int) async throws {
        var waited = 0
        while sync.personalEventsMerged < count, waited < 250 {
            try await Task.sleep(for: .milliseconds(20)) // test: bounded wait for the drain to reach the events
            waited += 1
        }
        #expect(sync.personalEventsMerged == count)
    }

    /// Waits until `list-personal` was asked more than `reads` times.
    private func asked(_ channel: ReplayDaemonChannel, after reads: Int) async throws {
        var waited = 0
        while channel.listPersonalRequests == reads, waited < 250 {
            try await Task.sleep(for: .milliseconds(20)) // test: bounded wait for the read the coarse event asks for
            waited += 1
        }
        #expect(channel.listPersonalRequests > reads, "the coarse change did not ask")
    }
}
#endif
