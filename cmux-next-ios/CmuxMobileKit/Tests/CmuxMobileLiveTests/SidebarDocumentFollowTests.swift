#if canImport(CmuxMobileLinkFFI)  // The rows are merged in Rust: the phone's library, not linked on the kit's macOS host.
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A phone on a slow link read the Mac's whole sidebar again after every change on the Mac: while a
/// Mac with 1,200 to 1,400 workspaces added 100 in a minute, 24 to 30 `sidebar.get` replies of 38 to
/// 41 KB and 26 to 30 `list-personal` replies of 65 to 73 KB on the wire (2026-12-11).
///
/// With a Mac that sends the document's changed rows (`sidebar-doc-deltas-v1`) and takes `known` on
/// `list-personal` (`list-personal-known-v1`), the list draws the Mac's order from the rows, reads
/// the document whole only when they do not follow what it holds, and always ends with what a fresh
/// read answers.
///
/// The documents and events here are in the daemon's own shape (cmux-tui-core
/// `server/tests/sidebar_doc_deltas.rs` prints them): the follower refuses a document it would not
/// write back row for row.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct SidebarDocumentFollowTests {
    static let capabilities = [ArrangementReads.documentDeltasCapability, ArrangementReads.personalKnownCapability]

    static func item(_ ws: String, order: String) -> String {
        #"{"body":{"ref":{"session_id":"r","workspace_id":"ws_\#(ws)"},"type":"workspace"},"id":"itm_w_r_ws_\#(ws)","order":"\#(order)","section":"sec_m_r","shows_label":true}"#
    }

    static let sections = #"[{"align":"leading","arrangement":"list","id":"sec_top","keeps_closed":false,"kind":{"type":"builtin"},"look":"built_in","order":"A","region":"top","scroll":"fixed","shows_title":true},{"align":"leading","arrangement":"list","id":"sec_pinned","keeps_closed":true,"kind":{"type":"pinned"},"look":"built_in","order":"K","region":"top","scroll":"fixed","shows_title":false},{"align":"leading","arrangement":"list","id":"sec_m_r","keeps_closed":false,"kind":{"session_id":"r","type":"machine"},"look":"list","order":"U","region":"middle","scroll":"flow","shows_title":true,"title":"mac"},{"align":"leading","arrangement":"inline","id":"sec_bottom","keeps_closed":false,"kind":{"type":"builtin"},"look":"built_in","order":"o","region":"bottom","scroll":"fixed","shows_title":true}]"#

    /// A `sidebar.get` reply whose machine section draws `rows` (workspace number, order key), in order.
    static func document(_ rows: [(String, String)], revision: Int) -> String {
        let home = #"{"body":{"id":"cmux/home","type":"app"},"id":"itm_home","order":"K","section":"sec_top","shows_label":true}"#
        let account = #"{"body":{"id":"account","type":"builtin"},"id":"itm_account","order":"V","section":"sec_bottom","shows_label":false}"#
        let items = [home] + rows.map { item($0.0, order: $0.1) } + [account]
        return #"{"ok":true,"result":{"items":["# + items.joined(separator: ",") + #"],"revision":"\#(revision)","sections":\#(sections)}}"#
    }

    /// The daemon's event for the step `from` -> `to` that places `rows` again.
    static func changed(from: Int, to: Int, _ rows: [(String, String)]) -> String {
        let changes = rows.map { #"{"id":"itm_w_r_ws_\#($0.0)","kind":"state_upsert","resource":"sidebar_item","value":\#(item($0.0, order: $0.1))}"# }
        return #"{"changes":["# + changes.joined(separator: ",") + #"],"event":"sidebar-doc-changed","previous_revision":"\#(from)","revision":"\#(to)"}"#
    }

    /// A `list-personal` reply to a request with `known`: the workspaces in `order`.
    static func personal(_ order: [String], revision: Int) -> String {
        let rows = order.enumerated().map { #"{"session_id":"r","workspace_key":"w\#($0.element)","index":\#($0.offset),"group":null}"# }
        return #"{"ok":true,"data":{"personal_revision":\#(revision),"registry_id":"r","workspaces":["# + rows.joined(separator: ",") + #"],"groups":[],"pins":[],"profiles":[]}}"#
    }

    static let first = document([("1", "a"), ("2", "b"), ("3", "c"), ("4", "d")], revision: 5)

    /// A list bound to a Mac that sends rows, with the Mac's four workspaces in the daemon's order.
    func bound() async throws -> (sync: WorkspaceSync, channel: ReplayDaemonChannel, updates: AsyncStream<DaemonTree>,
                                  end: AsyncStream<DaemonTree>.Continuation) {
        let channel = ReplayDaemonChannel(snapshotBody: WorkspaceMacOrderTests.four, capabilities: Self.capabilities,
                                          personalBody: Self.personal(["1", "2", "3", "4"], revision: 1), documentBody: Self.first)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(WorkspaceMacOrderTests.drawn(try #require(sync.tree)) == ["w1", "w2", "w3", "w4"])
        let (updates, continuation) = AsyncStream<DaemonTree>.makeStream()
        sync.onTree = { continuation.yield($0) }
        sync.onRows = { tree, _, _ in continuation.yield(tree) }
        return (sync, channel, updates, continuation)
    }

    /// What a phone that read everything again would hold: the arrangement of fresh replies.
    static func fresh(personal: String, document: String) -> SidebarArrangement {
        WorkspaceSync.arrangement(personal: Data(personal.utf8), layout: nil, document: Data(document.utf8))
    }

    /// A row moved on the Mac reaches the list as its changed row: the document is not read again,
    /// the old layout is never asked, and the arrangement is the one fresh replies give.
    @Test func aMoveOnTheMacArrivesAsItsChangedRow() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let documentReads = channel.sidebarDocumentRequests
        #expect(channel.sidebarLayoutRequests == 0, "a Mac that answers the document was asked its old layout")

        // The Mac moves four to the top.
        let moved = Self.document([("4", "A"), ("1", "a"), ("2", "b"), ("3", "c")], revision: 6)
        let personal = Self.personal(["4", "1", "2", "3"], revision: 2)
        channel.replaceDocument(moved)
        channel.replacePersonal(personal)
        channel.emitBatch([Self.changed(from: 5, to: 6, [("4", "A")]), #"{"event":"personal-changed","personal_revision":2}"#])
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w2", "w3"] }
        _ = try await sync.listNow()

        #expect(sync.documentEventsMerged == 1)
        #expect(channel.sidebarDocumentRequests == documentReads, "the document was read whole again")
        #expect(channel.sidebarLayoutRequests == 0)
        #expect(sync.arrangement == Self.fresh(personal: personal, document: moved), "not what a fresh read answers")
        #expect(WorkspaceMacOrderTests.drawn(try #require(sync.tree)) == ["w4", "w1", "w2", "w3"])
        await sync.unbind()
    }

    /// Rows that skip a revision (one was lost) are not applied: the document is read whole once,
    /// the list is the Mac's, and the rows after it apply in place again.
    @Test func rowsThatSkipARevisionReadTheDocumentOnce() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let documentReads = channel.sidebarDocumentRequests

        // Revision 6 (two moved to the end) never arrives; 7 moves four to the top.
        let second = Self.document([("4", "A"), ("1", "a"), ("3", "c"), ("2", "z")], revision: 7)
        var personal = Self.personal(["4", "1", "3", "2"], revision: 3)
        channel.replaceDocument(second)
        channel.replacePersonal(personal)
        channel.emitBatch([Self.changed(from: 6, to: 7, [("4", "A")]), #"{"event":"personal-changed","personal_revision":3}"#])
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w3", "w2"] }
        _ = try await sync.listNow()
        #expect(sync.documentEventsMerged == 0, "rows that skip a revision were applied")
        #expect(channel.sidebarDocumentRequests == documentReads + 1, "a gap is one whole read")
        #expect(sync.arrangement == Self.fresh(personal: personal, document: second))

        // The next rows follow the document read: in place.
        let third = Self.document([("1", "a"), ("3", "c"), ("2", "z"), ("4", "zz")], revision: 8)
        personal = Self.personal(["1", "3", "2", "4"], revision: 4)
        channel.replaceDocument(third)
        channel.replacePersonal(personal)
        channel.emitBatch([Self.changed(from: 7, to: 8, [("4", "zz")]), #"{"event":"personal-changed","personal_revision":4}"#])
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w1", "w3", "w2", "w4"] }
        _ = try await sync.listNow()
        #expect(sync.documentEventsMerged == 1)
        #expect(channel.sidebarDocumentRequests == documentReads + 1)
        #expect(sync.arrangement == Self.fresh(personal: personal, document: third))
        await sync.unbind()
    }

    /// Rows from a newer Mac that this build would not write back as sent (a field it does not
    /// know) are not trusted: the document is read whole.
    @Test func rowsThisBuildDoesNotReadWholeReadTheDocument() async throws {
        let (sync, channel, updates, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let documentReads = channel.sidebarDocumentRequests

        let moved = Self.document([("4", "A"), ("1", "a"), ("2", "b"), ("3", "c")], revision: 6)
        let personal = Self.personal(["4", "1", "2", "3"], revision: 2)
        channel.replaceDocument(moved)
        channel.replacePersonal(personal)
        let newer = Self.changed(from: 5, to: 6, [("4", "A")]).replacingOccurrences(of: #""shows_label":true"#, with: #""shows_label":true,"from_a_newer_mac":1"#)
        channel.emitBatch([newer, #"{"event":"personal-changed","personal_revision":2}"#])
        _ = try await replayValue(updates) { WorkspaceMacOrderTests.drawn($0) == ["w4", "w1", "w2", "w3"] }
        _ = try await sync.listNow()
        #expect(sync.documentEventsMerged == 0)
        #expect(channel.sidebarDocumentRequests == documentReads + 1)
        #expect(sync.arrangement == Self.fresh(personal: personal, document: moved))
        await sync.unbind()
    }

    /// A coarse change that moved no personal record (a layout change) reads `list-personal` with
    /// what is held and is answered `unchanged`; the order held stays, and the document is not read.
    @Test func aChangeThatMovedNoPersonalRecordKeepsTheReplyHeld() async throws {
        let (sync, channel, _, end) = try await bound()
        defer { end.finish(); channel.finish() }
        let documentReads = channel.sidebarDocumentRequests
        let personalReads = channel.listPersonalRequests
        let before = try #require(sync.arrangement)
        #expect(before.rows?.count == 4)

        sync.handle(.treeChanged)
        // The change asks once the drain reaches it: a list already on its way goes first.
        var waited = 0
        while channel.listPersonalRequests == personalReads, waited < 250 {
            try await Task.sleep(for: .milliseconds(20)) // test: bounded wait for the read the coarse event asks for
            waited += 1
        }
        _ = try await sync.listNow()
        #expect(channel.listPersonalRequests > personalReads, "the coarse change did not ask")
        #expect(channel.unchangedPersonalReplies == channel.listPersonalRequests - personalReads, "a read was answered whole")
        #expect(sync.arrangement == before)
        #expect(channel.sidebarDocumentRequests == documentReads)
        await sync.unbind()
    }
}
#endif
