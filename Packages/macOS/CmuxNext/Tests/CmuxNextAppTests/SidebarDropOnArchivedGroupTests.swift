import Foundation
@testable import CmuxNextSidebar
import Testing

/// A drag's drop on or inside an archived group (`SidebarDocStore.drop`): the row joins the group and the group stays
/// archived, in one change. The one move a drop used to send there unarchives the group, so a row could not be dragged
/// into an archived group at all: the group left the Archive with it. The reducer plans the ops (`sidebar_doc::plan`,
/// its `drop` plan, which has its own tests for what each plan leaves); these read what the app sends for a drop.
@MainActor @Suite(.serialized) struct SidebarDropOnArchivedGroupTests {
    private static let section = "sec_m_s-local"
    /// This Mac: `w_a`, `w_c`, the live group `g_l` (`m_p` pinned inside it, `m_q`), then the archived rows: `w_d`,
    /// the group `g_m` that archived with its members (`m1`, `m2`, each archived), and last the group `g_h` archived
    /// by hand (its members `h1`, `h2` keep no mark). Last, so that archiving it again leaves it where it was: a
    /// group with an archived sibling after it takes one more op, a move back before that sibling.
    private static let document = Data(#"""
    {"revision":"1","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
     "items":[{"id":"w_a","section":"sec_m_s-local","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"a"}}},
              {"id":"w_c","section":"sec_m_s-local","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"c"}}},
              {"id":"g_l","section":"sec_m_s-local","order":"c","body":{"type":"group","name":"Live"}},
              {"id":"m_p","section":"sec_m_s-local","parent":"g_l","order":"a","extra":{"pinned":true},
               "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"p"}}},
              {"id":"m_q","section":"sec_m_s-local","parent":"g_l","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"q"}}},
              {"id":"w_d","section":"sec_m_s-local","order":"d","extra":{"archived":true},
               "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"d"}}},
              {"id":"g_h","section":"sec_m_s-local","order":"f","extra":{"archived":true},"body":{"type":"group","name":"By hand"}},
              {"id":"h1","section":"sec_m_s-local","parent":"g_h","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"h1"}}},
              {"id":"h2","section":"sec_m_s-local","parent":"g_h","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"h2"}}},
              {"id":"g_m","section":"sec_m_s-local","order":"e","extra":{"archived":true,"archived_by":"members"},
               "body":{"type":"group","name":"With its members"}},
              {"id":"m1","section":"sec_m_s-local","parent":"g_m","order":"a","extra":{"archived":true},
               "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"m1"}}},
              {"id":"m2","section":"sec_m_s-local","parent":"g_m","order":"b","extra":{"archived":true},
               "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"m2"}}}]}
    """#.utf8)

    /// Answers the load at once, keeps every change it is asked for and holds its reply until the test releases it.
    @MainActor private final class Remote: SidebarDocRemote {
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var moves: [[String]] = []
        private(set) var applies: [Data] = []
        /// The moves and applies asked for so far.
        var asked: Int { moves.count + applies.count }
        var isAvailable: Bool { true }
        func get() async throws -> Data { SidebarDropOnArchivedGroupTests.document }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply {
            moves.append(items)
            return await hold()
        }

        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { await hold() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { await hold() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { await hold() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply {
            applies.append(ops)
            return await hold()
        }

        func release() {
            let waiting = held
            held = []
            for reply in waiting { reply.resume() }
        }

        private func hold() async -> SidebarDocReply {
            await withCheckedContinuation { held.append($0) }
            return SidebarDocReply(revision: 2, inverse: Data("[]".utf8))
        }
    }

    /// The words the store showed for refusals.
    @MainActor private final class Said {
        var words: [String] = []
    }

    /// Whether the linked reducer library plans a drag's drop. A test tree may link a library built before the plan:
    /// the store then sends the one move for every drop, as it did, and these tests would say nothing of the app.
    static func plansDrops() -> Bool {
        let mirror = SidebarMirror()
        guard mirror.load(document) != nil else { return false }
        let target: [String: Any] = ["section": section]
        if case .success = mirror.plan(["plan": "drop", "items": ["w_c"], "to": target]) { return true }
        return false
    }

    private static func loaded() async throws -> (SidebarDocStore, Remote) {
        let remote = Remote()
        let store = SidebarDocStore(remote: remote)
        store.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { store.isActive && store.isSettled }
        try #require(store.isActive && store.isSettled, "the document never loaded")
        return (store, remote)
    }

    /// Drops `items` at `target` and waits for the one change the drop sends.
    private static func drop(_ items: [String], at target: SidebarDocTarget, _ store: SidebarDocStore, _ remote: Remote) async {
        store.drop(items, to: target, title: "Move")
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { remote.asked == 1 }
    }

    /// The names of the ops of the one `sidebar.apply` the remote was asked for; empty when it was asked for none.
    private static func applied(_ remote: Remote) -> [String] {
        guard let data = remote.applies.first, let ops = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return ops.compactMap { $0["op"] as? String }
    }

    /// The names of the ops a drop of `w_a` on `group` plans on the document as the store shows it now: more than the
    /// one move only while `group` is archived there.
    private static func planned(on group: String, _ store: SidebarDocStore) -> [String] {
        let target = SidebarDocTarget(section: section, parent: group)
        guard case let .success(ops) = store.plan(["plan": "drop", "items": ["w_a"], "to": target.jsonObject]) else { return [] }
        return ops.compactMap { $0["op"] as? String }
    }

    @Test(.enabled("the linked reducer library plans no drop") { await Self.plansDrops() })
    func aLiveRowDroppedOnAGroupArchivedByHandJoinsItInOneChangeAndTheGroupStaysArchived() async throws {
        let (store, remote) = try await Self.loaded()
        defer { remote.release() }
        await Self.drop(["w_c"], at: SidebarDocTarget(section: Self.section, parent: "g_h"), store, remote)
        #expect(remote.moves.isEmpty, "the drop was the one move, which unarchives the group")
        #expect(remote.applies.count == 1, "the drop is one change: \(remote.applies.count)")
        #expect(Self.applied(remote) == ["move", "archive"], "\(Self.applied(remote))")
        #expect(Self.planned(on: "g_h", store) == ["move", "archive"], "the group is no longer archived as the store shows it")
    }

    @Test(.enabled("the linked reducer library plans no drop") { await Self.plansDrops() })
    func aLiveRowDroppedBetweenTheMembersOfAGroupThatArchivedWithThemIsArchivedThere() async throws {
        let (store, remote) = try await Self.loaded()
        defer { remote.release() }
        await Self.drop(["w_c"], at: SidebarDocTarget(section: Self.section, parent: "g_m", after: "m1"), store, remote)
        #expect(remote.moves.isEmpty, "the drop was the one move, which unarchives the group")
        #expect(remote.applies.count == 1, "the drop is one change: \(remote.applies.count)")
        #expect(Self.applied(remote) == ["archive", "move"], "\(Self.applied(remote))")
        #expect(Self.planned(on: "g_m", store) == ["archive", "move"], "the group is no longer archived as the store shows it")
    }

    @Test(.enabled("the linked reducer library plans no drop") { await Self.plansDrops() })
    func anArchivedRowDroppedOnAnArchivedGroupIsTheOneMove() async throws {
        let (store, remote) = try await Self.loaded()
        defer { remote.release() }
        await Self.drop(["w_d"], at: SidebarDocTarget(section: Self.section, parent: "g_h"), store, remote)
        #expect(remote.moves == [["w_d"]], "\(remote.moves)")
        #expect(remote.applies.isEmpty)
        #expect(Self.planned(on: "g_h", store) == ["move", "archive"], "the group is no longer archived as the store shows it")
    }

    @Test(.enabled("the linked reducer library plans no drop") { await Self.plansDrops() })
    func aDropThatMeetsNoArchivedGroupIsTheOneMove() async throws {
        let (store, remote) = try await Self.loaded()
        defer { remote.release() }
        await Self.drop(["w_c"], at: SidebarDocTarget(section: Self.section, parent: "g_l"), store, remote)
        #expect(remote.moves == [["w_c"]], "\(remote.moves)")
        #expect(remote.applies.isEmpty)
    }

    @Test(.enabled("the linked reducer library plans no drop") { await Self.plansDrops() })
    func aPinnedRowDroppedOnAnArchivedGroupIsRefusedWithThePinWordsAndNothingIsSent() async throws {
        let (store, remote) = try await Self.loaded()
        defer { remote.release() }
        let said = Said()
        store.onRefused = { said.words.append($0) }
        store.drop(["m_p"], to: SidebarDocTarget(section: Self.section, parent: "g_h"), title: "Move")
        #expect(said.words == [SidebarDocSendRefusal(code: "pinned").message], "\(said.words)")
        // No change was made: the list reads that as a refusal and puts the rows back.
        #expect(store.lastIntentKey == nil)
        for _ in 0..<20 { await Task.yield() }
        #expect(remote.asked == 0, "a refused drop was sent")
    }
}
