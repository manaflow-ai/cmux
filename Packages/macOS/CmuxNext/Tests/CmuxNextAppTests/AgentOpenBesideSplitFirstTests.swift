import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// Leo 2026-11-05: "things just don't open up fast enough on the right. / links. subagents. all". A subagent,
/// side chat or fork opened on a chat's right was made as a tab in the chat's own pane, waited for the
/// store to list it, and was then moved to a new split (`tab.moveToNewSplit`): two daemon round trips
/// before the split showed, with the tab in the chat's strip meanwhile. With `conversation-tab-split-v1` it
/// is made in its new split by one `new-conversation-tab {split}`, as a link's browser tab is
/// (LinkOpenSplitDirectTests): the split shows at once with the chat's stand-in, the chat's pane never
/// lists it, and nothing moves.
@MainActor @Suite(.serialized) struct AgentOpenBesideSplitFirstTests {
    /// What the faked `new-conversation-tab` was asked.
    @MainActor private final class Creates {
        var splits: [ConversationTabSplit?] = []
        let (heard, hear) = AsyncStream<Void>.makeStream()
    }

    private static let host = "install:split-first-test"

    /// One chat tab alone on its screen, on a daemon advertising `capabilities`; agent tab creates are faked
    /// (they record their `split` and refuse).
    private static func chat(capabilities: [DaemonCapability]) throws -> (AppServices, AgentTabStore, String, Creates) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let list = capabilities.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        let json = #"{"app":"cmux-tui","protocol":1,"session":"split-first","generation":"g1","capabilities":["# + list + "]}"
        store.noteHandshake(try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8)))
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 1), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "s-chat", harness: "codex"))
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [chat])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])]))
        let key = try #require(store.pane(PaneID(rawValue: 1))?.tabs.first?.id)
        let tabs = services.agentTabs
        tabs.localHost = host
        tabs.holdsTabs = { _ in true }
        tabs.reachable = { _ in true }
        tabs.locateScoped = { [weak services] _ in services.map { (pane: PaneID(rawValue: 1), daemon: $0.daemon) } }
        // Nothing on the chat's right, and the chat is wide enough to halve: a split right.
        tabs.rightColumnScoped = { _ in .init(sourceWidth: 1400) }
        tabs.seriallyScoped = { _, turn in turn({}); return true }
        tabs.openInMainPaneScoped = { _, _, _, _, _ in nil }
        let creates = Creates()
        tabs.create = { _, _, _, _, _, split in
            creates.splits.append(split)
            creates.hear.yield()
            throw CancellationError()
        }
        return (services, tabs, key, creates)
    }

    private static let served: [DaemonCapability] = [.agentSessionTabs, .conversationTabSplit, .splitClientKeys, .splitClientSplitID]

    /// A fork to the right (the chat's Fork to Right Split): made in its split, one create, never in the chat's pane.
    @Test(.timeLimit(.minutes(1))) func aForkToTheRightIsMadeInItsSplitNeverInTheChat() async throws {
        let (services, tabs, chat, creates) = try Self.chat(capabilities: Self.served)
        let store = services.daemon.store

        #expect(tabs.openFork("s-fork", at: .right, beside: chat))

        // The split shows now, before any reply: its provisional pane holds the fork's stand-in tab.
        let intent = try #require(store.pendingIntents.first)
        guard case .splitPane(let target, let direction, _, let provisional) = intent else {
            Issue.record("the fork did not open as a split intent: \(intent)")
            return
        }
        #expect(target == PaneID(rawValue: 1))
        #expect(direction == .right)
        #expect(provisional.tab?.kind == .conversation)
        #expect(store.pane(PaneID(rawValue: 1))?.tabs.map(\.surface) == [SurfaceID(rawValue: 1)], "the fork's tab showed in the chat's pane")

        if creates.splits.isEmpty { for await _ in creates.heard { break } }
        try #require(creates.splits.count == 1, "one new-conversation-tab, not a create and a move")
        #expect(creates.splits[0]?.direction == .right)
        #expect(creates.splits[0]?.paneID == provisional.paneID)
    }

    /// A subagent opened from its chat (`chat.subagentPane`) beside an empty right column: one create in its split.
    @Test(.timeLimit(.minutes(1))) func aSubagentOnTheRightIsMadeInItsSplit() async throws {
        let (services, tabs, chat, creates) = try Self.chat(capabilities: Self.served)
        let model = AgentPaneModel(host: NoHost(), sessionId: "s-chat")
        tabs.wireHeader(model, key: chat)
        let header = try #require(model.header)

        #expect(header.openSubagent("s-chat-\(UUID().uuidString.prefix(8))", "reviewer", true))

        #expect(services.daemon.store.pendingIntents.contains { if case .splitPane = $0 { true } else { false } },
                "the subagent's split did not show at once")
        if creates.splits.isEmpty { for await _ in creates.heard { break } }
        try #require(creates.splits.count == 1)
        #expect(creates.splits[0]?.direction == .right, "the subagent was made in the chat's pane, to be moved")
        withExtendedLifetime(model) {}
    }

    /// #36226 review: the subagent's tab decides at its first show (`view(for:)`) whether it takes the warm spare, from
    /// its reveal (`pendingTurns`). The split, and its provisional tab, show as the open returns, before the store has
    /// answered the create; the reveal recorded only once it answered (`created`) could come after that first show, and
    /// the pane then opened cold. Here the create never answers: the reveal is on the provisional tab all the same.
    @Test(.timeLimit(.minutes(1))) func aSubagentsRevealIsOnItsTabBeforeTheStoreAnswers() async throws {
        let (services, tabs, chat, creates) = try Self.chat(capabilities: Self.served)
        let model = AgentPaneModel(host: NoHost(), sessionId: "s-chat")
        tabs.wireHeader(model, key: chat)
        let header = try #require(model.header)

        #expect(header.openSubagent("s-chat-\(UUID().uuidString.prefix(8))", "reviewer", true))

        #expect(services.daemon.store.pendingIntents.contains { if case .splitPane = $0 { true } else { false } })
        #expect(tabs.pendingTurns.values.contains(AgentSubagentPanes.reveal("reviewer")),
                "the provisional tab can show (view(for:)) with no reveal, so it opens cold: \(tabs.pendingTurns)")
        if creates.splits.isEmpty { for await _ in creates.heard { break } }
        withExtendedLifetime(model) {}
    }

    /// The provisional tab wears the subagent's own title, tone, and icon immediately before the daemon answers,
    /// and rekeying migrates them to the daemon tab without flashing the parent chat's title.
    @Test(.timeLimit(.minutes(1))) func aSubagentProvisionalTabHasItsTitleAndToneBeforeTheStoreAnswers() async throws {
        let (services, tabs, chat, creates) = try Self.chat(capabilities: Self.served)
        let session = "s-chat-\(UUID().uuidString.prefix(8))"
        SubagentTabTitles.shared.name("reviewer", of: session, title: "NIGHTLY hand-off", tone: 2, mark: "claude")
        let model = AgentPaneModel(host: NoHost(), sessionId: session)
        tabs.wireHeader(model, key: chat)
        let header = try #require(model.header)

        #expect(header.openSubagent(session, "reviewer", true))
        let intent = try #require(services.daemon.store.pendingIntents.first)
        guard case .splitPane(_, _, _, let provisional) = intent,
              let provisionalTabID = provisional.tab?.tabResourceID?.rawValue else {
            Issue.record("expected splitPane provisional tab: \(intent)")
            return
        }
        #expect(SubagentTabTitles.shared.title(ofTab: provisionalTabID) == "NIGHTLY hand-off")
        #expect(SubagentTabTitles.shared.tone(ofTab: provisionalTabID) == 2)
        #expect(SubagentTabTitles.shared.icon(ofTab: provisionalTabID) == .harness("claude"))

        let realTabID = "tab_real_\(UUID().uuidString.prefix(8))"
        tabs.rekey(provisionalTabID, to: realTabID)
        #expect(SubagentTabTitles.shared.title(ofTab: provisionalTabID) == nil)
        #expect(SubagentTabTitles.shared.title(ofTab: realTabID) == "NIGHTLY hand-off")
        #expect(SubagentTabTitles.shared.tone(ofTab: realTabID) == 2)
        SubagentTabTitles.shared.clear(realTabID)

        if creates.splits.isEmpty { for await _ in creates.heard { break } }
        withExtendedLifetime(model) {}
    }

    /// If a view for the daemon's real tab was already built before `rekey` ran (e.g. a split event or snapshot
    /// arrived ahead of the RPC reply), `rekey` delivers the provisional tab's pending reveal to that view instead
    /// of stranding it in `pendingTurns` while the pane stays on the parent chat.
    @Test(.timeLimit(.minutes(1))) func rekeyDeliversStrandedSubagentRevealToAnExistingRealView() async throws {
        let session = "s-rekey-\(UUID().uuidString.prefix(8))"
        let realTab = "tab_real_\(UUID().uuidString.prefix(8))"
        let provisionalTab = "pending_tab_\(UUID().uuidString.lowercased())"
        let tabs = SpareSessionAdoptionTests.run(records: [realTab: SpareSessionAdoptionTests.chat(session)])
        let spare = try await SpareSessionAdoptionTests.connectedSpare(of: tabs)
        tabs.takeConnectedSpare = { spare }
        var scripts: [String] = []
        spare.evaluateScript = { scripts.append($0) }
        SubagentTabTitles.shared.name("agent-1", of: session, title: "Reviewer", tone: 4)

        // Simulate the race: pending reveal sits on the provisional tab while `view(for: realTab)` ran first.
        tabs.revealTurn(AgentSubagentPanes.reveal("agent-1"), in: provisionalTab)
        let realView = try #require(tabs.view(for: realTab))
        #expect(realView === spare)
        #expect(realView.model.shownSubagent == nil, "fixture: view opened before rekey had no subagent yet")

        tabs.rekey(provisionalTab, to: realTab)
        #expect(tabs.pendingTurns[realTab] == nil, "pending reveal must be delivered, not stranded")
        #expect(realView.model.shownSubagent == AgentPaneShownSubagent(subagent: "agent-1", session: session))
        let revealScript = try #require(scripts.first { $0.contains("cmuxAcpmuxBridge?.revealTurn") }, "\(scripts)")
        #expect(revealScript.contains("subagent:agent-1"))
        #expect(revealScript.contains(", 4, \"\(session)\")"))
    }

    /// Both `store.onTabCreated` (daemon echo) and `pending.result` (RPC reply) can invoke `rekey` for
    /// the same provisional -> real pair. The second call must be a no-op so it never writes a self-alias,
    /// drops `seenLive`, or replays `revealTurn` twice.
    @Test(.timeLimit(.minutes(1))) func doubleRekeyIsIdempotentAndDoesNotSelfAliasOrDuplicateReveal() async throws {
        let session = "s-rekey-twice-\(UUID().uuidString.prefix(8))"
        let realTab = "tab_real_\(UUID().uuidString.prefix(8))"
        let provisionalTab = "pending_tab_\(UUID().uuidString.lowercased())"
        let tabs = SpareSessionAdoptionTests.run(records: [realTab: SpareSessionAdoptionTests.chat(session)])
        let spare = try await SpareSessionAdoptionTests.connectedSpare(of: tabs)
        tabs.takeConnectedSpare = { spare }
        var scripts: [String] = []
        spare.evaluateScript = { scripts.append($0) }
        SubagentTabTitles.shared.name("agent-twice", of: session, title: "Twice", tone: 1)

        tabs.revealTurn(AgentSubagentPanes.reveal("agent-twice"), in: provisionalTab)
        _ = try #require(tabs.view(for: realTab))

        tabs.rekey(provisionalTab, to: realTab)
        let realKey = tabs.tabKey(realTab)
        tabs.seenLive.insert(realKey)
        let revealCountAfterFirst = scripts.filter { $0.contains("subagent:agent-twice") }.count
        #expect(revealCountAfterFirst == 1)

        tabs.rekey(provisionalTab, to: realTab)
        #expect(tabs.aliases[realKey] == nil, "second rekey must not create a self-alias on the real tab")
        #expect(tabs.seenLive.contains(realKey), "second rekey must not drop realTab from seenLive")
        #expect(scripts.filter { $0.contains("subagent:agent-twice") }.count == 1)
    }

    /// An older daemon (no `conversation-tab-split-v1`) keeps the make-and-move path: no `split`, which it would ignore.
    @Test(.timeLimit(.minutes(1))) func withoutTheCapabilityTheTabIsMadeInTheChatsPane() async throws {
        let (services, tabs, chat, creates) = try Self.chat(capabilities: [.agentSessionTabs, .splitClientKeys])
        #expect(tabs.openFork("s-fork-old", at: .right, beside: chat))
        #expect(!services.daemon.store.pendingIntents.contains { if case .splitPane = $0 { true } else { false } })
        if creates.splits.isEmpty { for await _ in creates.heard { break } }
        try #require(creates.splits.count == 1)
        #expect(creates.splits[0] == nil)
    }

    @Test func onlyRightAndDownAreMadeInTheirSplit() {
        #expect(SplitDirection(splitFirst: "right", served: true) == .right)
        #expect(SplitDirection(splitFirst: "down", served: true) == .down)
        #expect(SplitDirection(splitFirst: "left", served: true) == nil)
        #expect(SplitDirection(splitFirst: "up", served: true) == nil)
        #expect(SplitDirection(splitFirst: "right", served: false) == nil)
    }

    /// Cold-opening a Background tasks tab (no connected spare available) records `model.shownSubagent`
    /// immediately before the handshake finishes, and closing it does not keep it under the parent
    /// chat's session id in `retirer`.
    @Test(.timeLimit(.minutes(1))) func coldOpenBackgroundTasksSetsShownSubagentAndIsNotKeptUnderParentSession() async throws {
        let session = "s-cold-bg-\(UUID().uuidString.prefix(8))"
        let tab = "tab_bg_\(UUID().uuidString.prefix(8))"
        let tabs = SpareSessionAdoptionTests.run(records: [tab: SpareSessionAdoptionTests.chat(session)])
        tabs.takeConnectedSpare = { nil }
        tabs.revealTurn(AgentSubagentPanes.reveal("cmux:background-tasks"), in: tab)

        let view = try #require(tabs.view(for: tab))
        #expect(view.model.pendingRevealTurn == "subagent:cmux:background-tasks")
        #expect(view.model.shownSubagent == AgentPaneShownSubagent(subagent: "cmux:background-tasks", session: session))

        tabs.release(tab)
        #expect(tabs.retirer.takeKept(session) == nil, "closed Background tasks pane must not be reused as a parent chat page")
    }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }
}
