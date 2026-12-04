import AppKit
import CmuxNextAgentLanes
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import Foundation
import Synchronization
import Testing

/// What one measured step of ``ActionWakesSession`` woke and rebuilt: the observation trackings its change woke (by the
/// `#fileID:#line` of each woken tracking, `ObservationWakes`), and the control snapshot cache's per-workspace entries
/// that the publish after it built again (Search Tabs' chat titles, the topology entries).
struct ActionWakesCount: Sendable {
    var wakes: [String: Int] = [:]
    var titleBuilds = 0
    var infoBuilds = 0
    /// The parts of a far workspace's chat title build (``ActionWakesSession/probe()``) that the step changed: the
    /// shared values every workspace's title build reads.
    var farTitleReads: [String] = []

    var total: Int { wakes.values.reduce(0, +) }
}

/// A whole window of one acted workspace and `others` other workspaces, opened through the app's composition root
/// (`LargeSessionWindowFixture.withController(tree:keys:services:_:)`), with the two observers of every workspace that
/// the app starts after its first frame: the agent link places (`AppServices.startNonPaintServices`) and the control
/// snapshot publisher (`AppControl`), on display frames the test runs itself.
///
/// The acted workspace (shown) has one screen of three panes: pane 11 (2 terminals, 1 agent chat, 1 Chromium page),
/// pane 12 (2 terminals) and pane 13 (1 terminal), 11 left of 12 over 13. Every other workspace has one pane of the
/// STRESS mix (2 terminals, 2 Chromium pages, 1 WebKit page, 1 agent chat), except every fourth, which holds one agent
/// chat and nothing else (an agent chat workspace). Half the STRESS chats have a session; the others are New Tab pages.
@MainActor
final class ActionWakesSession {
    static let actedKey = "action-acted"
    static let handle = WorkspaceHandle(rawValue: 1)
    static let screen = ScreenID(rawValue: 1)
    static let p1 = PaneID(rawValue: 11), p2 = PaneID(rawValue: 12), p3 = PaneID(rawValue: 13)
    /// The session of the acted workspace's agent chat.
    static let actedSession = "s-action-acted"

    let services: AppServices
    let store: DaemonStore
    let controller: WindowController
    let publisher: ControlSnapshotPublisher
    let frames: ControlSnapshotSequenceTests.ManualFrames
    /// The last daemon event sequence this session applied.
    private(set) var sequence: UInt64
    /// The far workspace the probe reads, and the parts of its chat title build that fired since it was armed.
    private let far: WorkspaceModel?
    private let fired = ProbeFired()
    private var probes: [SingleArmedTracking] = []

    private init(services: AppServices, store: DaemonStore, controller: WindowController, publisher: ControlSnapshotPublisher,
                 frames: ControlSnapshotSequenceTests.ManualFrames, far: WorkspaceModel?) {
        self.services = services
        self.store = store
        self.controller = controller
        self.publisher = publisher
        self.frames = frames
        self.far = far
        sequence = store.appliedSequence
    }

    // MARK: The session

    static func key(_ workspace: Int) -> String { workspace == 1 ? actedKey : "action-ws-\(workspace)" }

    /// Tab `index` (1-based) of workspace `workspace` (1 is the acted one).
    static func surface(_ workspace: Int, _ index: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(workspace * 100 + index)) }

    private static func terminal(_ surface: SurfaceID) -> TabSnapshot { TabSnapshot(surface: surface, title: "zsh") }

    private static func page(_ surface: SurfaceID, engine: String) -> TabSnapshot {
        TabSnapshot(surface: surface, kind: .browser, url: "http://127.0.0.1:9/\(surface.rawValue)", browserRenderer: "frontend", browserEngine: engine)
    }

    private static func chat(_ surface: SurfaceID, session: String?) -> TabSnapshot {
        // Titled as a chat's record is: the address of the page that draws it (TabSearchFactsBuilder), so its name
        // comes from the title rule's fallback (New Tab page, Cloud start, subagent, chat title, workspace name).
        var chat = TabSnapshot(surface: surface, kind: .conversation, title: "about:blank", browserRenderer: "frontend")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: session, harness: nil))
        return chat
    }

    private static func acted() -> WorkspaceSnapshot {
        let s = { surface(1, $0) }
        let panes = [
            PaneSnapshot(id: p1, tabs: [terminal(s(1)), terminal(s(2)), chat(s(3), session: actedSession), page(s(4), engine: "cef")]),
            PaneSnapshot(id: p2, tabs: [terminal(s(5)), terminal(s(6))]),
            PaneSnapshot(id: p3, tabs: [terminal(s(7))]),
        ]
        // Named splits, as the daemon sends them (a split with no id is a provisional one, whose divider sends nothing).
        let layout = LayoutNode.split(id: CmuxNextDaemon.SplitID(rawValue: 1), resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(p1),
                                      b: .split(id: CmuxNextDaemon.SplitID(rawValue: 2), resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(p2), b: .leaf(p3)))
        return WorkspaceSnapshot(id: handle, key: WorkspaceKey(rawValue: actedKey), name: "acted",
                                 screens: [ScreenSnapshot(id: screen, layout: layout, panes: panes)])
    }

    private static func other(_ workspace: Int) -> WorkspaceSnapshot {
        let s = { surface(workspace, $0) }
        let tabs = workspace % 4 == 3 ? [chat(s(1), session: "s-action-\(workspace)")]
            : [terminal(s(1)), terminal(s(2)), page(s(3), engine: "cef"), page(s(4), engine: "cef"), page(s(5), engine: "webkit"),
               chat(s(6), session: workspace.isMultiple(of: 2) ? nil : "s-action-\(workspace)")]
        let pane = PaneID(rawValue: UInt64(workspace * 10 + 1))
        let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane), panes: [PaneSnapshot(id: pane, tabs: tabs)])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: key(workspace)),
                                 name: "workspace \(workspace)", screens: [screen])
    }

    static func tree(others: Int) -> DaemonTree {
        let workspaces = [acted()] + (2..<(others + 2)).map(other)
        var tree = DaemonTree(registryID: "s-local", workspaces: workspaces)
        tree.personal = PersonalState(workspaces: workspaces.enumerated().map { index, workspace in
            PersonalWorkspace(sessionID: "s-local", workspaceKey: workspace.key ?? WorkspaceKey(rawValue: ""), index: index)
        })
        return tree
    }

    /// Runs `body` on a whole window of the acted workspace and `others` other workspaces, then closes it.
    /// `agentPages`: the environment the agent pages read; nil gives them an address that loads nothing, `[:]` the
    /// bundled page (``LoadedAgentPageWakesDoNotGrowWithSessionTests``).
    static func open<T>(others: Int, agentPages: [String: String]? = nil,
                        _ body: @MainActor (ActionWakesSession) async throws -> T) async throws -> T {
        _ = NSApplication.shared
        // By default an inert address for the agent pages: no page loads, so none subscribes. A page that loaded
        // registered its view with the machine link, the link places and the chat header watch at the turn its load
        // ended, a wall-clock time: in the large session's later steps, after the small session's last one.
        let pages = agentPages ?? [AgentPaneSource.devURLVariable: "http://127.0.0.1:9"]
        let services = AppServices(environment: AppEnvironment.current([:]), agentPaneEnvironment: pages)
        let keys = (1..<(others + 2)).map(key)
        return try await LargeSessionWindowFixture.withController(tree: tree(others: others), keys: keys, services: services) { store, controller in
            // The wiring of `AppServices.startNonPaintServices` for the link places, alone (as WorkspaceListChangeWakeTests).
            services.attentionTabs.places.follow({ [weak services] in services?.linkPlaceWorkspaces() }, titles: .init(
                workspace: { [weak services] in services?.shownWorkspaceName($0) ?? $0.displayName },
                tabs: { [weak services] in services.map(SidebarBridge.tabTitle) ?? { $1.displayTitle } }))
            defer { services.attentionTabs.places.follow({ nil }, titles: .records) }
            // The control snapshot publisher, as `AppControl` starts it, on frames the test runs and a private
            // notification center (other suites' windows key and close on the default one).
            let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                       executor: ControlSnapshotSequenceTests.Executor(), configuration: .init(requestDeadline: .seconds(30)))
            let frames = ControlSnapshotSequenceTests.ManualFrames()
            let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
            publisher.start()
            defer { publisher.stop() }
            // As in the app: the first reconcile installs the store's list hook (a new workspace joins the window).
            services.windows.reconcileMembership()
            let far = store.workspaces.last { $0.key?.rawValue != actedKey && $0.screens.flatMap(\.panes).count == 1
                && $0.screens.flatMap(\.panes).flatMap(\.tabs).count == 6 }
            let session = ActionWakesSession(services: services, store: store, controller: controller, publisher: publisher,
                                             frames: frames, far: far)
            await session.settle()
            try #require(store.workspaces.count == others + 1, "fixture: \(store.workspaces.count) workspaces, not \(others + 1)")
            let shown = try session.content
            try #require(shown.panes.count == 3, "fixture: the window shows \(shown.panes.count) of the acted workspace's 3 panes")
            return try await body(session)
        }
    }

    // MARK: Driving it

    /// The shown workspace's content (the acted one until the switch steps).
    var content: WorkspaceContentController {
        get throws { try #require(controller.workspaceContent, "fixture: the window shows no workspace") }
    }

    /// The window's controller of pane `id`.
    func pane(_ id: PaneID) throws -> PaneController {
        try #require(content.panes.values.first { $0.pane.handle == id }, "fixture: the window shows no pane \(id.rawValue)")
    }

    func tab(_ surface: SurfaceID) throws -> TabModel {
        try #require(store.tab(surface: surface), "fixture: no tab \(surface.rawValue)")
    }

    /// Applies `events` as one daemon batch, each at the next sequence.
    func apply(_ events: [DaemonEvent]) {
        let batch = events.map { event -> DaemonEventEnvelope in
            sequence += 1
            return DaemonEventEnvelope(sequence: sequence, event: event)
        }
        _ = store.apply(batch: batch)
    }

    /// Runs the main-actor work that is queued (observation hops) and the publisher's frames, until both are done: a
    /// bounded number of turns, never a wait for time.
    func settle() async {
        for _ in 0..<50 {
            await LargeSessionWindowFixture.drainMain()
            if frames.isEmpty { return }
            frames.fire()
        }
    }

    /// The state every step starts from: the queued hops and the publisher's frames done (`settle`), and the window's
    /// sidebar at rest (`WindowController.settleSidebar`: its passes and row trackings armed again, the row feed's flush
    /// run now, not on a display frame), twice, so the hops the sidebar's own writes queued are done too. Before, the
    /// row feed flushed on the app's display link: a row tracking that one step woke was armed again before the next
    /// step in one session and after it in the other, and its wake moved between the steps (zoom in one session,
    /// unzoom in the other) while the totals over the run stayed near each other.
    func rest() async {
        for _ in 0..<2 {
            await settle()
            controller.settleSidebar()
        }
    }

    /// The wakes of `action` (its own turn, then the hops it queued and the control snapshot build of the read after it,
    /// all in the task the counter is set for), and the cache entries that publish built again. It starts at rest
    /// (`rest()`) with no suspension before the action. The sidebar is not driven inside the count: its deferred flush
    /// runs on a display frame, outside the counted task, so none of its writes is counted in any step.
    func measure(_ action: () throws -> Void) async throws -> ActionWakesCount {
        await rest()
        probe()
        let cache = publisher.workspaceInfos
        let (titles, infos) = (cache.tabTitles.builds, cache.entryBuilds)
        let wakes = ObservationWakes()
        try ObservationWakes.$current.withValue(wakes) { try action() }
        // Then a control read: the snapshot is built only for a reader, and this build is the one the counts bound.
        await ObservationWakes.$current.withValue(wakes) {
            await settle()
            publisher.publishIfStale()
        }
        return ActionWakesCount(wakes: wakes.bySite, titleBuilds: cache.tabTitles.builds - titles, infoBuilds: cache.entryBuilds - infos,
                                farTitleReads: fired.take())
    }

    // MARK: The far workspace's title reads

    /// Arms one tracking per part of the far workspace's chat title build (what `TabSearchFactsBuilder.titles` reads
    /// for it): a part that fires during a step read a value the step changed, though the far workspace is not acted on.
    private func probe() {
        _ = fired.take()
        probes = []
        guard let far, let chat = far.screens.flatMap(\.panes).flatMap(\.tabs).first(where: { $0.agentSession != nil }) else { return }
        let resolver = TabTitleResolver(services: services)
        let parts: [(String, () -> Void)] = [
            ("workspace name", { _ = AgentChatTabTitle.workspaceName(far) }),
            ("tab walk", { _ = far.screens.flatMap(\.panes).flatMap(\.tabs).map(\.agentSession) }),
            ("fronted", { _ = resolver.fronted(chat) }),
            ("fronted fallback", { _ = resolver.frontedFallbackTitle(chat) }),
            ("page", { _ = resolver.page(chat)?.title }),
            ("incognito", { _ = resolver.incognitoTitle(chat, nil) }),
            ("shows New Tab page", { _ = resolver.showsNewTabPage(chat) }),
            ("New Tab page title", { _ = resolver.newTabPageTitle(chat) }),
            ("subagent title", { _ = resolver.subagentTitle(chat) }),
            ("chat title", { _ = resolver.chatTitle(chat) }),
            ("Cloud start title", { _ = resolver.cloudStarts?.title(of: chat) }),
            ("strip title", { _ = TabItemMapping.shared.title(chat, fallbackTitle: { "" }) }),
            ("whole build", { _ = TabSearchFactsBuilder.titles([far], resolver) }),
        ]
        for (name, read) in parts {
            let tracking = SingleArmedTracking()
            tracking.track(shape: [], read) { [fired] in fired.add(name) }
            probes.append(tracking)
        }
    }
}

/// The probe parts that fired, written inside the mutation that fired them.
private nonisolated final class ProbeFired: Sendable {
    private let names = Mutex<[String]>([])

    func add(_ name: String) { names.withLock { $0.append(name) } }

    func take() -> [String] {
        names.withLock { names in
            defer { names = [] }
            return names
        }
    }
}
