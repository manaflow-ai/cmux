import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// NEW CHAT TAB 1451 (Aziz's NIGHTLY 84804ba3201f, 2026-12-06): five new agent chat tabs in a workspace nobody saw, in a
/// session of 1,451 workspaces, each stalled the main thread 715 to 1,327 ms. The hang journal named two owners: the
/// link places' per-workspace observations (`AgentPaneLinkPlaces.swift:130`, 7,451 runs in that minute: every workspace
/// named again on each new tab) and the control snapshot's frames (`Control.frames`, 800 ms over 37 runs: every
/// workspace's chat titles built again).
///
/// A new chat tab in one workspace must cost the same at 200 workspaces as at 2,000: the link places name that
/// workspace again and no other, and the control publish after it builds that workspace's titles only. This counts
/// that work (namings, title builds, topology visits), never time, for each step a new chat tab takes in the app:
/// the daemon lists the tab (`tab-added`, the path of `cmux agents chat new --workspace`), the chat's watch gives its
/// session a record, and the app's own New Agent Chat (a provisional tab the store's tab replaces, `AgentTabStore.open`).
///
/// Both owners named every workspace for one cause: the store's answer to the creation renamed the provisional tab in
/// `CloudFrontedChats` (`rekey`), a write of the fronts every tab title read, so every workspace's link places and every
/// workspace's chat titles ran again (cmux#76339 keys the fronts by tab). Each step also checks that it wakes none of the
/// reads one untouched workspace's names and titles make (``SharedReads``): any value every workspace reads is the same
/// stall again, whatever writes it.
@MainActor @Suite(.serialized)
struct NewChatTabWakesDoNotGrowWithSessionTests {
    /// The host the fixture's chats run on.
    static let host = "install:new-chat-tab-wakes"

    /// What one step cost.
    struct Cost: Equatable, CustomStringConvertible {
        /// Namings of a workspace's link places (each reads the workspace's name, every pane and every tab).
        var linkPlaceNamings = 0
        /// The workspaces the link places named again.
        var namedWorkspaces = 0
        /// Workspaces whose chat titles the control publish built again.
        var titleBuilds = 0
        /// Workspaces the control publish's topology pass visited.
        var topologyVisits = 0
        /// The reads of an untouched workspace (its name, its tabs' titles) the step woke: each is a shared value
        /// that every workspace's link places and chat titles read.
        var sharedReads: [String] = []

        var description: String {
            "link-place namings \(linkPlaceNamings) of \(namedWorkspaces) workspaces, title builds \(titleBuilds), "
                + "topology visits \(topologyVisits), shared reads woken \(sharedReads)"
        }
    }

    /// One whole window of `count` workspaces, each one pane of a terminal and an agent chat, with the link places
    /// followed as the app follows them and the control snapshot published on frames the test runs.
    @MainActor final class Rig {
        let services: AppServices
        let controller: WindowController
        let publisher: ControlSnapshotPublisher
        let frames: ControlSnapshotSequenceTests.ManualFrames
        /// Link-place namings by workspace id since the last ``take()``.
        var named: [String: Int] = [:]
        var store: DaemonStore { services.daemon.store }

        init(services: AppServices, controller: WindowController, publisher: ControlSnapshotPublisher,
             frames: ControlSnapshotSequenceTests.ManualFrames) {
            self.services = services
            self.controller = controller
            self.publisher = publisher
            self.frames = frames
        }
    }

    static func key(_ workspace: Int) -> String { "chat-ws-\(workspace)" }

    /// Surfaces: workspace `w`'s terminal is `2w - 1`, its chat `2w`; new tabs are past every workspace's.
    static func tree(_ count: Int) -> DaemonTree {
        var tree = DaemonTree(registryID: "s-local", workspaces: (1...count).map { workspace in
            let terminal = TabSnapshot(surface: SurfaceID(rawValue: UInt64(2 * workspace - 1)),
                                       tabResourceID: ResourceID(rawValue: "tab_\(workspace)_t"), kind: .pty, title: "zsh",
                                       cwd: "/tmp/chat/\(workspace)")
            var chat = TabSnapshot(surface: SurfaceID(rawValue: UInt64(2 * workspace)), tabResourceID: ResourceID(rawValue: "tab_\(workspace)_c"),
                                   kind: .conversation, title: "about:blank", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "s-\(workspace)", harness: "codex"))
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), resourceID: ResourceID(rawValue: "pane_\(workspace)"),
                                    tabs: [terminal, chat])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: key(workspace)),
                                     resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "workspace \(workspace)", screens: [screen])
        })
        tree.personal = PersonalState(workspaces: (1...count).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key($0)), index: $0 - 1)
        })
        return tree
    }

    static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// Runs the hops a change queued and the control frames they asked for, until both are done.
    static func settle(_ rig: Rig) async {
        for _ in 0..<50 {
            await drainMain()
            if rig.frames.isEmpty { return }
            rig.frames.fire()
        }
    }

    static func withRig<T>(_ count: Int, _ body: @MainActor (Rig) async throws -> T) async throws -> T {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["agent-session-tabs-v1"]}"#
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree(count))
        let tabs = services.agentTabs
        tabs.localHost = host
        tabs.holdsTabs = { _ in true }
        tabs.reachable = { _ in true }
        // The chats are this Mac's, as in the app: their titles come from this Mac's watch (`AgentTurnStateStore`).
        let turns = AgentTurnStateStore.shared, feeding = turns.localHost
        turns.localHost = host
        defer { turns.localHost = feeding }
        let keys = [key(count)] + (1..<count).map(key)
        let controller = try #require(services.windows.openWindow(workspaces: keys, frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close(); services.closeWindowsForTest() }
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        try #require(controller.workspaceContent).contentView.layoutSubtreeIfNeeded()
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: ControlSnapshotSequenceTests.Executor(), configuration: .init(requestDeadline: .seconds(30)))
        let frames = ControlSnapshotSequenceTests.ManualFrames()
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        let rig = Rig(services: services, controller: controller, publisher: publisher, frames: frames)
        // The wiring of `AppServices.startNonPaintServices`, with each workspace naming counted.
        services.attentionTabs.places.follow({ [weak services] in services?.linkPlaceWorkspaces() }, titles: .init(
            workspace: { [weak services, weak rig] workspace in
                rig?.named[workspace.id, default: 0] += 1
                return services?.shownWorkspaceName(workspace) ?? workspace.displayName
            },
            tabs: { [weak services] in services.map(SidebarBridge.tabTitle) ?? { $1.displayTitle } }))
        defer { services.attentionTabs.places.follow({ nil }, titles: .records) }
        for _ in 0..<50 where rig.named.count < count { await drainMain() }
        try #require(rig.named.count == count, "fixture: the link places named \(rig.named.count) of \(count) workspaces")
        services.windows.reconcileMembership()
        await settle(rig)
        try #require(store.workspaces.count == count, "fixture: \(store.workspaces.count) workspaces, not \(count)")
        return try await body(rig)
    }

    /// Runs `step` and everything it queued; what it cost.
    static func measure(_ rig: Rig, _ name: String, size: Int, _ step: @MainActor () async throws -> Void) async throws -> Cost {
        await settle(rig)
        rig.named = [:]
        let titles = rig.publisher.workspaceInfos.tabTitles.workspaceBuilds
        let visits = rig.publisher.workspaceInfos.workspaceVisits
        let probes = try SharedReads(rig)
        try await step()
        await settle(rig)
        // The control publish the next read would ask for: a change no read asks about builds no snapshot, so the
        // step's publish is made here, once, to keep its cost counted (chat titles built, workspaces visited).
        rig.publisher.publishNow()
        let cost = Cost(linkPlaceNamings: rig.named.values.reduce(0, +), namedWorkspaces: rig.named.count,
                        titleBuilds: rig.publisher.workspaceInfos.tabTitles.workspaceBuilds - titles,
                        topologyVisits: rig.publisher.workspaceInfos.workspaceVisits - visits, sharedReads: probes.fired.sorted())
        // Every count, also when the test passes.
        print("NewChatTab \(size) \(name): \(cost)")
        return cost
    }

    /// What the link places and the control snapshot's chat titles read of one untouched workspace (the second): its
    /// shown name (`AppServices.shownWorkspaceName`), its tabs' titles (`SidebarBridge.tabTitle`) and its chats' Search
    /// Tabs titles (`TabTitleResolver`), each in its own tracking. A step in another workspace that wakes one changed a
    /// value every workspace reads: in a session of W workspaces it names W workspaces again.
    @MainActor final class SharedReads {
        private(set) var fired: Set<String> = []

        init(_ rig: Rig) throws {
            let services = rig.services
            let workspace = try #require(rig.store.workspaces.first { $0.key?.rawValue == key(2) }, "fixture: no second workspace")
            let tabs = try #require(workspace.screens.first?.panes.first?.tabs, "fixture: the second workspace has no pane")
            try #require(tabs.count == 2, "fixture: the second workspace has \(tabs.count) tabs, not 2")
            let (terminal, chat) = (tabs[0], tabs[1])
            let title = SidebarBridge.tabTitle(services)
            let resolver = TabTitleResolver(services: services)
            arm("workspace name") { services.shownWorkspaceName(workspace) }
            arm("terminal title") { title(workspace, terminal) }
            arm("chat title") { title(workspace, chat) }
            arm("Search Tabs chat title") { resolver.title(chat) }
        }

        private func arm(_ name: String, _ read: @escaping @MainActor () -> String) {
            withObservationTracking { _ = read() } onChange: { [weak self] in
                MainActor.assumeIsolated { _ = self?.fired.insert(name) }
            }
        }
    }

    /// The costs of a new chat tab's steps in a session of `count` workspaces, in a hidden workspace (the fifth).
    static func costs(_ count: Int) async throws -> [String: Cost] {
        try await withRig(count) { rig in
            var costs: [String: Cost] = [:]
            let store = rig.store
            let target = 5
            // `cmux agents chat new --workspace`: the daemon lists the new chat's tab in the workspace.
            var chat = TabSnapshot(surface: SurfaceID(rawValue: 900_001), tabResourceID: ResourceID(rawValue: "tab_new_daemon"),
                                   kind: .conversation, title: "about:blank", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "s-new-daemon-\(count)", harness: "codex"))
            costs["tab added"] = try await measure(rig, "tab added", size: count) {
                _ = store.apply(.tabAdded(TabDelta(workspace: WorkspaceHandle(rawValue: UInt64(target)), screen: ScreenID(rawValue: UInt64(target)),
                                                   pane: PaneID(rawValue: UInt64(target)), surface: 900_001, index: 2, entity: chat)))
            }
            // The chat's watch gives its session a record (a title, a working turn).
            costs["session record"] = try await measure(rig, "session record", size: count) {
                AgentTurnStateStore.shared.apply(session: "s-new-daemon-\(count)", sessionName: "bench chat", state: .working, lastMessage: nil,
                                                 muted: false, title: "bench chat", detail: nil)
            }
            // The app's New Agent Chat in the same pane: a provisional tab, then the store's.
            let tabs = rig.services.agentTabs
            tabs.create = { pane, _, record, _, _, _ in
                var made = TabSnapshot(surface: SurfaceID(rawValue: 900_002), tabResourceID: ResourceID(rawValue: "tab_new_app"),
                                       kind: .conversation, title: "about:blank", browserRenderer: "frontend")
                made.conversation = ConversationTabRef(agentSession: record)
                _ = store.apply(.tabAdded(TabDelta(workspace: WorkspaceHandle(rawValue: UInt64(target)), screen: ScreenID(rawValue: UInt64(target)),
                                                   pane: pane, surface: 900_002, index: 3, entity: made)))
                return (AgentTabCreated(key: store.tab(surface: made.surface)?.id ?? "tab_new_app", surface: made.surface), nil)
            }
            costs["app new chat"] = try await measure(rig, "app new chat", size: count) {
                let pending = try tabs.open(in: PaneID(rawValue: UInt64(target)), of: rig.services.daemon, session: "s-new-app-\(count)")
                _ = try await pending.value()
            }
            return costs
        }
    }

    /// The most link-place namings of one step: the app's New Agent Chat changes its workspace twice, once for the
    /// provisional tab and once when the store's tab replaces it; every other step once.
    static let namingBound = 2

    @Test(.timeLimit(.minutes(10)))
    func aNewChatTabCostsAsMuchAtTwoThousandWorkspacesAsAtTwoHundred() async throws {
        let small = try await Self.costs(200)
        let large = try await Self.costs(2_000)
        try #require(small.count == 3 && large.count == 3, "fixture: \(small.count) and \(large.count) steps measured, not 3")
        for step in small.keys.sorted() {
            let (atSmall, atLarge) = (try #require(small[step]), try #require(large[step]))
            #expect(atSmall.linkPlaceNamings > 0 || step == "session record",
                    "fixture: a new chat tab's \(step) named no link places (the counter is not wired)")
            #expect(atLarge == atSmall, "a new chat tab's \(step) cost \(atSmall) at 200 workspaces and \(atLarge) at 2,000")
            for (size, cost) in [(200, atSmall), (2_000, atLarge)] {
                #expect(cost.namedWorkspaces <= 1 && cost.linkPlaceNamings <= Self.namingBound,
                        "a new chat tab's \(step) in one workspace named the link places of \(cost.namedWorkspaces) workspaces at \(size)")
                #expect(cost.titleBuilds <= 1,
                        "the control publish after a new chat tab's \(step) built the chat titles of \(cost.titleBuilds) workspaces at \(size)")
                #expect(cost.sharedReads.isEmpty,
                        "a new chat tab's \(step) in another workspace woke these reads of an untouched workspace at \(size): \(cost.sharedReads)")
            }
        }
    }
}
