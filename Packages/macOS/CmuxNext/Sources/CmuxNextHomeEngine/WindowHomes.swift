public import CmuxNextDaemon
import CmuxNextHomeModel
import Foundation
import os

/// What ``WindowHomes`` needs of the app's windows and daemon: one-line forwards (`AppServices`).
@MainActor
public protocol WindowHomeHost: AnyObject {
    /// The store's home workspace, once the store reported it.
    var windowHomeStoreHome: WorkspaceModel? { get }
    /// The local daemon's connection and store.
    var windowHomeConnection: DaemonConnection? { get }
    var windowHomeStore: DaemonStore { get }
    /// Returns once the local store applied every event before `connection`'s last reply.
    func windowHomeApplied(_ connection: DaemonConnection) async
    /// The workspaces window `window` lists, and the open window that lists `workspace`.
    func windowHomeMembers(_ window: String) -> [String]
    func windowHomeOpenOwner(of workspace: String) -> String?
    /// Whether window `window` is registered and open, and each registered window's workspaces.
    func windowHomeIsOpen(_ window: String) -> Bool
    var windowHomeWindows: [String: [String]] { get }
    /// Closes `workspace` on its daemon (a window Home its window no longer has a place for).
    func windowHomeClose(_ workspace: String)
    func windowHomeWorkspace(_ id: String) -> WorkspaceModel?
    /// The space window `window` shows, when the local store has it (rooms, data-model.md 3).
    func windowHomeRoom(_ window: String) -> ProfileID?
    /// Shows `workspace` in window `window`, taking it there; never in another window.
    func windowHomeShow(_ workspace: String, in window: String)
    /// Claims the workspace about to be made for `window`, or drops that claim.
    func windowHomeClaim(_ workspace: String, window: String)
    func windowHomeDropClaim(_ workspace: String)
    /// Runs `create` with `workspace` held out of its window until its first tab shows.
    func windowHomeHold(_ workspace: String, _ create: () async throws -> Bool?) async throws
    /// The app's move of a tab into a new left chat dock (``HomeDock/Dock``).
    func windowHomeDock(_ tab: TabModel, _ anchor: PaneModel, _ respawn: SplitRespawn?, _ pinned: Bool,
                        _ done: @escaping @MainActor (Bool) -> Void)
}

/// Each window's own Home (cmux#27880). The store has one home workspace, and a workspace lives
/// in one window: Home clicked in a second window brought the first window forward with its Home,
/// and moving that Home over would have taken the first window's panes and tabs with it. A window
/// that does not hold the store's home gets a Home of its own the first time it shows Home: a
/// workspace holding Home's page tab in the pinned chat dock (``WorkspaceModel/isWindowHome``),
/// with an empty right column. Its page is the same Messages/Channels view over the one Home
/// service, so the Chief chat is shared; what opens beside it stays in that window.
@MainActor
public final class WindowHomes {
    private enum MakeError: Error { case workspaceNotApplied }
    /// The origin of a window Home's page tab creation key.
    static let origin = "cmux-next-window-home"
    private weak var host: (any WindowHomeHost)?
    /// Window Homes being made, by window id, so a second click joins the first.
    private var making: [String: Task<WorkspaceModel?, Never>] = [:]
    /// One dock run at a time per window Home: a connect's run waits for a creation's (or an
    /// earlier connect's) instead of sending a second dock move. The window Homes this app made
    /// (only those it ever closes), and those whose close was sent, so a sync meanwhile does not
    /// send it again.
    private var docks: [String: Task<Void, Never>] = [:]
    private var made: Set<String> = []
    private var closing: Set<String> = []
    /// Workspace events can arrive after a failed creation. Keep the claim until the late workspace
    /// becomes observable, then close it before releasing the claim so reconciliation cannot place it.
    private var pendingClose: Set<String> = []
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "home")

    /// The app's one ``HomeDockSettle``: the store's Home's dock steps and every window Home's dock move
    /// (``HomeDock``), so no caller is handed the pane a move closes.
    public let settle = HomeDockSettle()

    public init(host: any WindowHomeHost) {
        self.host = host
    }

    /// The Home window `window` shows: the store's home when the window holds it, else the
    /// window's own Home, else the store's home when no other open window holds it. Nil when
    /// another open window holds the store's home and this one has no Home yet.
    public func home(in window: String) -> WorkspaceModel? {
        guard let host else { return nil }
        let store = host.windowHomeStoreHome
        let members = host.windowHomeMembers(window)
        // `cloud_home.window_home` (cmux-home-rules `cloud_home/windows.rs`) picks; the fallback is the store's Home.
        let request = HomeRequest(window: window, store: store?.id, members: members,
                                  windowHomes: members.filter { host.windowHomeWorkspace($0)?.isWindowHome == true },
                                  storeOwner: store.flatMap { host.windowHomeOpenOwner(of: $0.id) })
        guard let reply: HomeReply = try? HomeRules.call("cloud_home.window_home", request) else { return store }
        guard let id = reply.home else { return nil }
        return id == store?.id ? store : host.windowHomeWorkspace(id)
    }

    private nonisolated struct HomeRequest: Encodable {
        let window: String
        let store: String?
        let members: [String]
        let windowHomes: [String]
        let storeOwner: String?
    }

    private nonisolated struct HomeReply: Decodable { let home: String? }

    /// Shows window `window`'s Home in that window, making it first when it has none. Never acts
    /// in another window. Returns the Home once it is in the store (nil: it could not be made).
    @discardableResult
    public func show(in window: String) async -> WorkspaceModel? {
        if let home = home(in: window) {
            host?.windowHomeShow(home.id, in: window)
            return home
        }
        if let pending = making[window] { return await pending.value }
        // task-owner: one window Home creation per window (joined by later clicks), bounded by the daemon replies
        let task = Task { @MainActor [weak self] () -> WorkspaceModel? in
            defer { self?.making[window] = nil }
            return await self?.make(in: window)
        }
        making[window] = task
        return await task.value
    }

    /// One window Home: the workspace and its page tab, held out of the window until the page is
    /// there, so the window shows it in one step with no workspace row; then the page goes into
    /// the pinned chat dock as the store's Home does (``HomeDock/ensure``).
    private func make(in window: String) async -> WorkspaceModel? {
        guard let host, let connection = host.windowHomeConnection else { return nil }
        let store = host.windowHomeStore
        let key = WorkspaceKey.generate()
        // Claimed first, so the reconcile that places it puts it in this window and selects it there.
        made.insert(key.rawValue)
        host.windowHomeClaim(key.rawValue, window: window)
        do {
            defer { if !host.windowHomeIsOpen(window) { close(key.rawValue) } }
            try await host.windowHomeHold(key.rawValue) {
                // Born in its window's space, as every new workspace is (WorkspaceSpawner), so that space lists it
                // (spaces-overhaul-DESIGN.md rule 5). Unpinned it showed only in the default space, and a window on
                // another (New Window opens one, rule 3) took it in but never showed it (MW-1b).
                if let room = host.windowHomeRoom(window), let session = store.registryID {
                    try await DaemonConnection.retryingLateReplies(PinWorkspaceRequest.command) {
                        try await connection.pinWorkspace(session: session, key: key, to: room)
                    }
                }
                try await connection.createWorkspace(name: HomeStrings.title, key: key)
                await host.windowHomeApplied(connection)
                // A daemon reply can arrive before the store has applied the workspace event. Treat
                // that as a failed creation so the catch path drops the claim and closes the orphan
                // instead of returning nil and leaving a blank Home row to appear later.
                guard let workspace = store.workspace(id: key.rawValue) else {
                    throw MakeError.workspaceNotApplied
                }
                _ = try await connection.request(NewConversationTabRequest(page: HomeDock.page, workspace: workspace.handle, origin: Self.origin,
                                                                           mutationID: UUID().uuidString.lowercased()))
                return true
            }
        } catch {
            logger.error("window home: \(String(describing: error), privacy: .public)")
            // A workspace made without its page would stay as an empty "Home" row.
            host.windowHomeDropClaim(key.rawValue)
            if host.windowHomeWorkspace(key.rawValue) != nil {
                close(key.rawValue)
            } else {
                pendingClose.insert(key.rawValue)
            }
            return nil
        }
        // The window closed while its Home was made: the Home went elsewhere, and is closed.
        guard host.windowHomeIsOpen(window), let home = host.windowHomeWorkspace(key.rawValue) else { return nil }
        await ensureDock(home, connection)
        return home
    }

    /// Every window Home's page in its pinned chat dock, on each connect as the store's Home: a
    /// dock move a quit or a reconnect cut off is made then.
    public func ensureDocks(_ connection: DaemonConnection) async {
        guard let host else { return }
        for home in host.windowHomeStore.workspaces where home.isWindowHome { await ensureDock(home, connection) }
    }

    private func ensureDock(_ home: WorkspaceModel, _ connection: DaemonConnection) async {
        guard let host, let resource = home.resourceID else { return }
        let id = home.id, earlier = docks[id], logger = logger, settle = settle
        // task-owner: one dock run per window Home after the one before it (each bounded by its daemon replies)
        let run = Task { @MainActor in
            await earlier?.value
            let step = await HomeDock().ensure(connection, store: host.windowHomeStore, home: resource, settle: settle,
                                               dock: { host.windowHomeDock($0, $1, $2, $3, $4) })
            logger.info("window home \(id, privacy: .public): \(step, privacy: .public)")
        }
        docks[id] = run
        await run.value
    }

    /// After a window membership change (`previous`: each window's workspaces before it): a
    /// window Home this app made that moved from another of its windows into one with a Home
    /// already (its window closed into another, without window records, or its closed group was
    /// released) closes, so no window holds a second, hidden one. A window Home this app did not
    /// make (another client's) is never closed here.
    public func closeSurplus(previous: [String: [String]]) {
        guard let host else { return }
        var workspaces: [String: SurplusWorkspace] = [:]
        let ids = Set(host.windowHomeWindows.values.joined()).union(pendingClose).union(closing).union(docks.keys)
        for id in ids {
            guard let workspace = host.windowHomeWorkspace(id) else { continue }
            workspaces[id] = SurplusWorkspace(anyHome: workspace.isAnyHome, windowHome: workspace.isWindowHome, kind: workspace.kind ?? "")
        }
        // `cloud_home.window_surplus` (cmux-home-rules `cloud_home/windows.rs`) decides what closes and what is kept.
        let request = SurplusRequest(windows: host.windowHomeWindows, previous: previous, workspaces: workspaces, made: made,
                                     pendingClose: pendingClose, closing: closing, docks: Set(docks.keys))
        guard let reply: SurplusReply = try? HomeRules.call("cloud_home.window_surplus", request) else { return }
        for id in reply.closePending {
            close(id)
            host.windowHomeDropClaim(id)
        }
        pendingClose = Set(reply.pending)
        for id in reply.close { close(id) }
        closing = closing.filter { reply.closing.contains($0) }
        docks = docks.filter { reply.docks.contains($0.key) }
    }

    private nonisolated struct SurplusWorkspace: Encodable {
        let anyHome: Bool
        let windowHome: Bool
        let kind: String
    }

    private nonisolated struct SurplusRequest: Encodable {
        let windows: [String: [String]]
        let previous: [String: [String]]
        let workspaces: [String: SurplusWorkspace]
        let made: Set<String>
        let pendingClose: Set<String>
        let closing: Set<String>
        let docks: Set<String>
    }

    private nonisolated struct SurplusReply: Decodable {
        let closePending: [String]
        let pending: [String]
        let close: [String]
        let closing: [String]
        let docks: [String]
    }

    private func close(_ workspace: String) {
        guard let host, host.windowHomeWorkspace(workspace) != nil, closing.insert(workspace).inserted else { return }
        host.windowHomeClose(workspace)
    }
}
