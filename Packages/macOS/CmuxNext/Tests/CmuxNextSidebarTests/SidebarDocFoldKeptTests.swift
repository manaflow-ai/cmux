@testable import CmuxNextSidebar
import Foundation
import Testing

/// A group folded by its header while the daemon is away keeps its fold. The window shows a fold in the click's own
/// turn and the store then tells the document; `drops` counts the times the store told the window to take the fold
/// back. Silence is no refusal: a fold no ask was answered for stays, and goes out again when the document loads.
///
/// user 2026-12-08, the app up before its session: "Toggling a workspace group doesn't work". Each click folded the
/// group, the four asks failed at once as not connected, and the store dropped the fold in the same moment.
/// One line per case: `FOLD-KEPT case=... asked=N answered=N drops=N`.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct SidebarDocFoldKeptTests {
    static func document(collapsed: Bool) -> Data {
        Data(#"""
        {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[{"id":"g_1","section":"sec_m_s-local","order":"a","body":{"type":"group","name":"One","collapsed":\#(collapsed)}},
                  {"id":"w_a","section":"sec_m_s-local","parent":"g_1","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"a"}}}]}
        """#.utf8)
    }

    /// The daemon side. Away: not connected, no document and every ask fails at once with no answer. Silent: it serves
    /// the document and answers no change. It keeps the fold each ask carried and the folds it answered.
    @MainActor final class Remote: SidebarDocRemote {
        enum Mood { case away, silent, refusing, answering }
        var mood = Mood.away
        var document = SidebarDocFoldKeptTests.document(collapsed: false)
        private(set) var asked: [Bool?] = []
        private(set) var answered: [Bool?] = []
        var isAvailable: Bool { mood != .away }
        func get() async throws -> Data {
            if mood == .away { throw SidebarDocUnsettled() }
            return document
        }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply {
            let fold = Self.fold(in: ops)
            asked.append(fold)
            switch mood {
            case .away, .silent: throw SidebarDocUnsettled()
            case .refusing: throw SidebarMirror.Refusal(code: "unknown_item")
            case .answering:
                answered.append(fold)
                return SidebarDocReply(revision: 2, inverse: Data(#"[{"op":"group.update","id":"g_1","patch":{"collapsed":\#(fold != true)}}]"#.utf8))
            }
        }

        /// The fold a `group.update` of `ops` sets; nil when it sets none.
        static func fold(in ops: Data) -> Bool? {
            let list = (try? JSONSerialization.jsonObject(with: ops)) as? [[String: Any]]
            return (list?.first?["patch"] as? [String: Any])?["collapsed"] as? Bool
        }
    }

    /// A store that shows the launch snapshot's document (group `g_1`, open) before the daemon answers.
    static func launched(_ remote: Remote) throws -> SidebarDocStore {
        let store = SidebarDocStore(remote: remote)
        try #require(store.loadProvisional(document(collapsed: false)), "the launch snapshot's document did not load")
        return store
    }

    static func line(_ name: String, _ remote: Remote, _ drops: Int) {
        print("FOLD-KEPT case=\(name) asked=\(remote.asked.count) answered=\(remote.answered.count) drops=\(drops)")
    }

    /// The bug: the app shows its snapshot, the daemon is not there yet, the person folds a group.
    @Test func aFoldClickedWhileTheDaemonIsAwayStaysAndGoesOutAtTheLoad() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var drops = 0
        store.setGroupCollapsed("g_1", true) { drops += 1 }
        await store.settled()
        Self.line("away", remote, drops)
        #expect(remote.asked == [true, true, true, true], "the fold was not asked four times: \(remote.asked)")
        #expect(drops == 0, "no ask was answered and the fold was taken back \(drops) time(s): the click did nothing")
        // The daemon comes up: the document loads, without the fold.
        remote.mood = .answering
        store.refresh()
        await store.settled()
        Self.line("away-then-loaded", remote, drops)
        #expect(remote.asked.count == 5, "the kept fold was sent \(remote.asked.count - 4) time(s) after the load, not once")
        #expect(remote.answered == [true], "the daemon was not told the fold the window shows: \(remote.answered)")
        #expect(drops == 0, "the fold was taken back after the load")
    }

    /// Three clicks on one group while the daemon is away: the last one is the fold the document gets, once.
    @Test func theLastClickOnAGroupIsTheOneSent() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var drops = 0
        for collapsed in [true, false, true] {
            store.setGroupCollapsed("g_1", collapsed) { drops += 1 }
            await store.settled()
        }
        remote.mood = .answering
        store.refresh()
        await store.settled()
        Self.line("three-clicks", remote, drops)
        #expect(remote.asked.count == 13, "twelve asks while away and one after the load were expected: \(remote.asked.count)")
        #expect(remote.answered == [true], "the document did not get the last click's fold, once: \(remote.answered)")
        #expect(drops == 0, "a click's fold was taken back \(drops) time(s)")
    }

    /// An ask reached the daemon and its reply was lost: the loaded document holds the fold, and nothing is sent.
    @Test func aDocumentThatHoldsTheFoldEndsItWithNoSend() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var drops = 0
        store.setGroupCollapsed("g_1", true) { drops += 1 }
        await store.settled()
        remote.document = Self.document(collapsed: true)
        remote.mood = .answering
        store.refresh()
        await store.settled()
        Self.line("held-by-document", remote, drops)
        #expect(remote.asked.count == 4, "a fold the document holds was sent again: \(remote.asked.count) asks")
        #expect(drops == 0, "the fold the document holds was taken back")
    }

    /// A refusal is an answer: the fold goes back, as before.
    @Test func aRefusedFoldIsTakenBack() async throws {
        let remote = Remote()
        remote.mood = .answering
        let store = try Self.launched(remote)
        store.refresh()
        await store.settled()
        remote.mood = .refusing
        var drops = 0
        store.setGroupCollapsed("g_1", true) { drops += 1 }
        await store.settled()
        Self.line("refused", remote, drops)
        #expect(remote.asked == [true], "a refused fold was asked again: \(remote.asked)")
        #expect(drops == 1, "the refused fold was taken back \(drops) time(s), not once")
    }

    /// A daemon that serves the document and answers no fold: each load sends the fold again, and after three loads
    /// it ends as an unanswered change always did (the fold goes back, once).
    @Test func aDaemonThatNeverAnswersEndsTheFoldAfterThreeLoads() async throws {
        let remote = Remote()
        remote.mood = .silent
        let store = try Self.launched(remote)
        store.refresh()
        await store.settled()
        var drops = 0
        store.setGroupCollapsed("g_1", true) { drops += 1 }
        await store.settled()
        Self.line("never-answered", remote, drops)
        #expect(remote.asked.count == 16, "four asks, then four after each of three loads, were expected: \(remote.asked.count)")
        #expect(drops == 1, "the fold nobody answered was taken back \(drops) time(s), not once at the end")
    }
}
