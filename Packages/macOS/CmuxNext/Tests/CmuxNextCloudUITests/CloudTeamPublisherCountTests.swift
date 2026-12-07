import AppKit
@testable import CmuxNextCloudUI
@testable import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
import Foundation
import Testing

/// The Cloud team publisher (lane D) with 200 and with 2,000 chats on the person's Cloud machine. It used to read every
/// Cloud chat's title, agent and attention (and check its ids) at each change of any one, then compare every chat with
/// what it had published. Now each chat has its own observation and one chat's change marks that chat alone to send.
///
/// The count (``ObservationWork``, no clock): what the publisher looks at after ONE chat's agent starts working, at
/// both sizes; and the one publish it sends. The old read's size is printed beside it.
@MainActor @Suite(.serialized)
struct CloudTeamPublisherCountTests {
    static let vm = "vm_count1"

    /// The person, signed in to a team, with one Cloud machine.
    @MainActor final class Host: CloudTeamHost {
        let store: DaemonStore
        init(store: DaemonStore) { self.store = store }
        func cloudTeamCall(_ path: String, _ body: [String: Any], team: String?) async throws -> [String: Any] { [:] }
        var cloudTeamSignedIn: Bool { true }
        var cloudTeamID: String? { "team-1" }
        var cloudTeamUserID: String? { "user-1" }
        var cloudTeamMachineIDs: [String] { [CloudTeamPublisherCountTests.vm] }
        func cloudTeamStore(_ vm: String) -> DaemonStore? { vm == CloudTeamPublisherCountTests.vm ? store : nil }
        func cloudTeamStatus(_ vm: String) -> String? { "running" }
        var cloudTeamActiveMachine: String? { nil }
        var cloudTeamActiveWorkspaceKey: String? { nil }
        func cloudTeamWorkspace(_ id: String) -> WorkspaceModel? { nil }
        func cloudTeamWorkspaceMachine(_ id: String) -> String? { nil }
        func cloudTeamRevealTab(_ id: String, intent: WindowActivation.Intent) -> Bool { false }
        func cloudTeamWindow(workspace key: String) -> NSWindow? { nil }
        func cloudTeamShowWindow(_ window: NSWindow, intent: WindowActivation.Intent) {}
        var cloudTeamTokens: ThemeTokens { ThemeScope.app.tokens }
    }

    /// The publishes TeamDO was sent: each one's session and activity.
    @MainActor final class Sent {
        var publishes: [(session: String, activity: String)] = []
    }

    /// `chats` workspaces on the Cloud machine, each one chat tab of its own acpmux session.
    private static func store(chats: Int) throws -> DaemonStore {
        let snapshots = (1...chats).map { chat in
            var tab = TabSnapshot(surface: SurfaceID(rawValue: UInt64(chat)), tabResourceID: ResourceID(rawValue: "tab_\(chat)"),
                                  kind: .conversation, title: "chat \(chat)", browserRenderer: "frontend")
            tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:cloud", session: "s-\(chat)", harness: "claude"))
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(chat)), tabs: [tab])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(chat)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(chat)), key: WorkspaceKey(rawValue: "cloud-ws-\(chat)"),
                                     name: "workspace \(chat)", screens: [screen])
        }
        let store = DaemonStore()
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-cloud","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: DaemonTree(registryID: "s-cloud", workspaces: snapshots))
        try #require(store.liveTabs.count == chats, "fixture: the store has \(store.liveTabs.count) of \(chats) tabs")
        try #require(store.liveTabs.allSatisfy { $0.agentSession?.session != nil }, "fixture: a tab is not a chat")
        return store
    }

    /// Runs the main actor's queue until `fact` holds: yields, no wait for time to pass (the limit only ends a red run).
    private static func until(_ fact: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(120))
        while !fact() {
            guard clock.now < limit else { return false }
            await Task.yield()
        }
        return true
    }

    @Test(.timeLimit(.minutes(4)), arguments: [200, 2_000])
    func oneChatsChangeIsReadAndPublishedAlone(chats: Int) async throws {
        let daemon = try Self.store(chats: chats)
        let host = Host(store: daemon)
        let sent = Sent()
        let store = CloudTeamSessionStore(transport: { _, body, _ in
            let params = body["params"] as? [String: Any] ?? [:]
            sent.publishes.append((params["session"] as? String ?? "", params["activity"] as? String ?? ""))
            return ["value": [String: Any]()]
        }, activeTeam: { "team-1" })
        let publisher = CloudTeamPublisher(host: host, store: store)
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { publisher.start() }
        defer { publisher.stop() }
        // The first read publishes every chat once.
        try #require(await Self.until { sent.publishes.count == chats && work.byStep["CloudTeamPublisher.chats"] == chats },
                     "fixture: \(sent.publishes.count) of \(chats) chats published: \(work.byStep)")
        try #require(await Self.until { (work.byStep["CloudTeamPublisher.pending"] ?? 0) >= chats })

        // The change: one chat's agent starts working.
        let tab = try #require(daemon.liveTabs.first { $0.agentSession?.session == "s-\(chats / 2)" })
        work.reset()
        tab.setAgent(AgentStatus(surface: tab.surface, state: .working, session: "c-1", agent: "claude"))
        try #require(await Self.until { sent.publishes.count == chats + 1 }, "the team never heard the chat work")
        let steps = work.byStep
        print("cloud team publisher, \(chats) chats, one chat works: chats mapped \(steps["ObservedItems.map"] ?? 0), listed \(steps["ObservedItems.list"] ?? 0), looked at to send \(steps["CloudTeamPublisher.pending"] ?? 0), published 1 (the old read: \(chats) chats read and compared)")
        #expect(sent.publishes.last?.session == "s-\(chats / 2)" && sent.publishes.last?.activity == "working")
        #expect(steps["ObservedItems.map"] == 1, "one chat's change mapped \(steps["ObservedItems.map"] ?? 0) chats: \(steps)")
        #expect(steps["ObservedItems.list"] == nil && steps["CloudTeamPublisher.chats"] == nil, "one chat's change passed over every chat: \(steps)")
        #expect(steps["CloudTeamPublisher.chat"] == 1, "\(steps)")
        #expect(steps["CloudTeamPublisher.pending"] == 1, "the drain looked at \(steps["CloudTeamPublisher.pending"] ?? 0) chats: \(steps)")
        #expect(sent.publishes.count == chats + 1)
    }
}
