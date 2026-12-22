import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextSidebar
import Foundation
import Testing

/// The Priority view lists the person's agent chats, never a Home Chief's own turn or compactor
/// sessions, which the Chief purges seconds to minutes after their one prompt: a row drawn for
/// one opened on a chat already deleted. acpmux decides it (`hub/views/sidebar_open.rs` `requires_open`,
/// `cmux.chief.role` `turn` / `compactor`) and says so in `lane.requiresOpen`; these tests drive
/// the app's watch with the lines that acpmux sends (synthetic rows) and read the panel.
@MainActor @Suite(.serialized)
struct SidebarPriorityChiefInternalTests {
    private func line(_ object: [String: Any]) throws -> AgentTurnStateFeed.Message {
        try #require(AgentTurnStateFeed.Message(line: try JSONSerialization.data(withJSONObject: object)))
    }

    /// One `_acpmux/session_changed` with the session's whole row, in its state for a minute (an idle row
    /// ages out of the view after a while, so not since 1970).
    private func changed(_ id: String, cwd: String, state: String, requiresOpen: Bool, tags: [String: String] = [:]) throws
        -> AgentTurnStateFeed.Message {
        let since = (Date().timeIntervalSince1970 - 60) * 1000
        return try line(["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": id, "kind": "status",
            "session": ["sessionId": id, "name": id, "cwd": cwd, "status": "idle", "tags": tags,
                        "lane": ["state": state, "since": since, "requiresOpen": requiresOpen]],
        ]])
    }

    /// acpmux's purge of `id` (`server/delivery.rs`): the row that went, nothing more.
    private func purged(_ id: String) throws -> AgentTurnStateFeed.Message {
        try line(["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": id, "session": ["sessionId": id], "kind": "purged", "recordKind": "purged", "seq": 9,
        ]])
    }

    private func feed(_ lanes: AgentLaneStore) -> (AgentTurnStateFeed, SidebarPriorityFeed) {
        let watch = AgentTurnStateFeed(socketPath: "/nonexistent/priority-chief-internal.sock", turns: AgentTurnStateStore(), lanes: lanes)
        let chats = AgentPriorityChats(marks: AgentPriorityMarks(defaults: nil), stores: [lanes], checksFailing: { _ in false }) { _, _ in }
        let priority = SidebarPriorityFeed(settings: .init(enabled: { true }, shown: { true }),
                                           hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {}),
                                           chats: chats)
        return (watch, priority)
    }

    @Test func aChiefsTurnAndCompactorSessionsListNoRow() throws {
        let lanes = AgentLaneStore()
        let (watch, priority) = feed(lanes)
        let previous = AgentTurnStateFeed.purged
        AgentTurnStateFeed.purged = { _ in }
        defer { AgentTurnStateFeed.purged = previous }
        watch.handle(try changed("person-chat", cwd: "/src/app", state: "input", requiresOpen: false))
        watch.handle(try changed("chief-turn", cwd: "/home/chief/session", state: "working", requiresOpen: true,
                                 tags: ["cmux.chief": "home-1", "cmux.chief.role": "turn"]))
        watch.handle(try changed("chief-compactor", cwd: "/home/chief/codex/slot-2", state: "idle", requiresOpen: true,
                                 tags: ["cmux.chief": "home-1", "cmux.chief.role": "compactor"]))
        #expect(lanes.lanes.count == 3, "the store keeps every lane; only the Priority view leaves them out")
        #expect(priority.panel()?.entries.map(\.id) == ["person-chat"])
    }

    @Test func aPurgedSessionsRowGoesAtOnce() throws {
        let lanes = AgentLaneStore()
        let (watch, priority) = feed(lanes)
        var deleted: [String] = []
        let previous = AgentTurnStateFeed.purged
        AgentTurnStateFeed.purged = { deleted.append($0) }
        defer { AgentTurnStateFeed.purged = previous }
        watch.handle(try changed("person-chat", cwd: "/src/app", state: "input", requiresOpen: false))
        watch.handle(try changed("other-chat", cwd: "/src/web", state: "idle", requiresOpen: false))
        #expect(Set(priority.panel()?.entries.map(\.id) ?? []) == ["person-chat", "other-chat"])
        watch.handle(try purged("person-chat"))
        #expect(lanes.lanes["person-chat"] == nil, "a purge drops the lane")
        #expect(priority.panel()?.entries.map(\.id) == ["other-chat"], "a purged chat's row stayed in the Priority view")
        #expect(deleted == ["person-chat"])
    }
}
