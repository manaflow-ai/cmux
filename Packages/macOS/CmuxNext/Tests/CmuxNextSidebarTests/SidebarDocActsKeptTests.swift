@testable import CmuxNextSidebar
import Foundation
import Testing

/// The person's own move, pin or unpin made while the daemon is away is kept, not lost. The store asks four times;
/// when no ask was answered it said "no answer" at once and the next document load took the change back. Silence is
/// no refusal: the change stays pending, and the load asks it again under the same key, in the order made.
/// `told` counts the refusals shown to the person.
///
/// user 2026-12-08, the app up before its session, on a fold: "Toggling a workspace group doesn't work"; a pin, an
/// unpin or a drop made in the same seconds went back when the session came up.
/// One line per case: `ACT-KEPT case=... asked=N answered=N told=N`.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct SidebarDocActsKeptTests {
    static let section = "sec_m_s-local"
    /// Pinned holds `w_p`; the machine lists `w_a`, `w_b`, `w_c` and the group `g_1` (`w_g`).
    static let document = Data(#"""
    {"revision":"1","sections":[{"id":"sec_pinned","kind":{"type":"pinned"}},
                                {"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
     "items":[{"id":"w_p","section":"sec_pinned","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"p"}}},
              {"id":"w_a","section":"sec_m_s-local","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"a"}}},
              {"id":"w_b","section":"sec_m_s-local","order":"b","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"b"}}},
              {"id":"w_c","section":"sec_m_s-local","order":"c","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"c"}}},
              {"id":"g_1","section":"sec_m_s-local","order":"d","body":{"type":"group","name":"One"}},
              {"id":"w_g","section":"sec_m_s-local","parent":"g_1","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"g"}}}]}
    """#.utf8)

    /// One ask as the daemon side saw it: the request and its idempotency key.
    nonisolated struct Ask: Hashable, Sendable {
        var act: String
        var key: String
    }

    /// The daemon side. Away: not connected, no document, and every ask fails at once with no answer. Silent: it
    /// serves the document and answers no change. It keeps each ask in the order sent, and the ones it answered.
    /// A pin's ask takes one more turn than the others, so the asks of a pin give up after those of a later change.
    @MainActor final class Remote: SidebarDocRemote {
        nonisolated enum Mood: Sendable { case away, silent, refusing, answering }
        var mood = Mood.away
        private(set) var asked: [Ask] = []
        private(set) var answered: [Ask] = []
        var isAvailable: Bool { mood != .away }
        func get() async throws -> Data {
            if mood == .away { throw SidebarDocUnsettled() }
            return SidebarDocActsKeptTests.document
        }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { try reply(note("move", key)) }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply {
            let ask = note("pin", key)
            await Task.yield()
            return try reply(ask)
        }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { try reply(note("unpin", key)) }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { try reply(note("adopt", key)) }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { try reply(note("apply", key)) }

        private func note(_ act: String, _ key: String) -> Ask {
            let ask = Ask(act: act, key: key)
            asked.append(ask)
            return ask
        }

        private func reply(_ ask: Ask) throws -> SidebarDocReply {
            switch mood {
            case .away, .silent: throw SidebarDocUnsettled()
            case .refusing: throw SidebarMirror.Refusal(code: "cross_machine")
            case .answering:
                answered.append(ask)
                return SidebarDocReply(revision: 2, inverse: Data(#"[{"op":"move","items":["w_c"],"to":{"section":"sec_m_s-local"}}]"#.utf8))
            }
        }
    }

    /// A store that shows the launch snapshot's document before the daemon answers.
    static func launched(_ remote: Remote) throws -> SidebarDocStore {
        let store = SidebarDocStore(remote: remote)
        try #require(store.loadProvisional(document), "the launch snapshot's document did not load")
        return store
    }

    /// The person's drop: `w_c` above `w_a`.
    static func drop(_ store: SidebarDocStore) {
        store.move(["w_c"], to: SidebarDocTarget(section: section, before: "w_a"), title: "Move")
    }

    static func line(_ name: String, _ remote: Remote, _ told: [String]) {
        print("ACT-KEPT case=\(name) asked=\(remote.asked.count) answered=\(remote.answered.count) told=\(told.count)")
    }

    /// The bug: the app shows its snapshot, the daemon is not there yet, the person drops a row.
    @Test func aDropMadeWhileTheDaemonIsAwayIsKeptAndSentAtTheLoad() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var told: [String] = []
        store.onRefused = { told.append($0) }
        Self.drop(store)
        await store.settled()
        Self.line("away", remote, told)
        #expect(remote.asked.count == 4, "the drop was not asked four times: \(remote.asked.count)")
        #expect(told.isEmpty, "no ask was answered and the person was told the drop failed: \(told)")
        // The daemon comes up: the document loads, without the drop.
        remote.mood = .answering
        store.refresh()
        await store.settled()
        Self.line("away-then-loaded", remote, told)
        #expect(remote.asked.count == 5, "the kept drop was sent \(remote.asked.count - 4) time(s) after the load, not once")
        #expect(remote.answered.count == 1, "the daemon was not told the drop the rows show: \(remote.answered)")
        #expect(Set(remote.asked).count == 1, "the drop went out under more than one key, or as another request: \(remote.asked)")
        #expect(told.isEmpty, "the person was told the drop failed: \(told)")
    }

    /// A pin, a drop and an unpin made while the daemon is away go out in the order made, each under its own key,
    /// though the pin's asks gave up last.
    @Test func keptActsGoOutInTheOrderMade() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var told: [String] = []
        store.onRefused = { told.append($0) }
        store.pin(["w_b"], title: "Pin")
        Self.drop(store)
        store.unpin(["w_p"], title: "Unpin")
        await store.settled()
        #expect(remote.asked.last?.act == "pin", "the pin's asks did not give up last: \(remote.asked.map(\.act))")
        remote.mood = .answering
        store.refresh()
        await store.settled()
        Self.line("three-acts", remote, told)
        #expect(remote.asked.count == 15, "twelve asks while away and three after the load were expected: \(remote.asked.count)")
        #expect(remote.asked.suffix(3).map(\.act) == ["pin", "move", "unpin"], "the kept acts went out as \(remote.asked.suffix(3).map(\.act))")
        #expect(Set(remote.asked.map(\.key)).count == 3, "an act went out under a second key: \(remote.asked)")
        #expect(remote.answered.count == 3, "the daemon answered \(remote.answered.count) of the three acts")
        #expect(told.isEmpty, "the person was told an act failed: \(told)")
    }

    /// The daemon's refusal of a kept drop is an answer: the person is told, once, and nothing is sent again.
    @Test func aKeptDropTheDaemonRefusesIsToldOnce() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var told: [String] = []
        store.onRefused = { told.append($0) }
        Self.drop(store)
        await store.settled()
        #expect(told.isEmpty, "no ask was answered and the person was told the drop failed: \(told)")
        remote.mood = .refusing
        store.refresh()
        await store.settled()
        Self.line("refused-at-the-load", remote, told)
        #expect(remote.asked.count == 5, "the kept drop was sent \(remote.asked.count - 4) time(s) after the load, not once")
        #expect(told.count == 1, "the refused drop was told \(told.count) time(s), not once")
    }

    /// A daemon that serves the document and answers no change: each load asks the drop again, and after three
    /// loads it ends as an unanswered change always did (the person is told, once).
    @Test func aDaemonThatNeverAnswersEndsTheDropAfterThreeLoads() async throws {
        let remote = Remote()
        remote.mood = .silent
        let store = try Self.launched(remote)
        store.refresh()
        await store.settled()
        var told: [String] = []
        store.onRefused = { told.append($0) }
        Self.drop(store)
        await store.settled()
        Self.line("never-answered", remote, told)
        #expect(remote.asked.count == 16, "four asks, then four after each of three loads, were expected: \(remote.asked.count)")
        #expect(told.count == 1, "the drop nobody answered was told \(told.count) time(s), not once at the end")
    }

    /// Only the person's own move, pin or unpin is kept: a change nobody here made, and a change of another kind (a
    /// rename), end as before, and the load sends neither again.
    @Test func aChangeNobodyHereMadeAndARenameAreNotSentLate() async throws {
        let remote = Remote()
        let store = try Self.launched(remote)
        var told: [String] = []
        store.onRefused = { told.append($0) }
        store.automatically { Self.drop(store) }
        await store.settled()
        #expect(told.isEmpty, "a change nobody here made was told to the person: \(told)")
        try store.sendChecked(ops: [["op": "group.update", "id": "g_1", "patch": ["name": "Two"]]], title: "Rename")
        await store.settled()
        #expect(told.count == 1, "the person's rename nobody answered was told \(told.count) time(s), not once")
        remote.mood = .answering
        store.refresh()
        await store.settled()
        Self.line("not-kept", remote, told)
        #expect(remote.asked.count == 8, "a change that is not kept was sent after the load: \(remote.asked.count) asks")
    }
}
