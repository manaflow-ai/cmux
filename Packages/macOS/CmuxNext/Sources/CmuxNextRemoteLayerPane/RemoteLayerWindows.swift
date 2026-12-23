import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextPages
import Foundation
import os

/// What ``RemoteLayerWindows`` needs of the app's windows and daemon: one-line forwards (`AppServices`). The first ones are
/// those each window's own Home uses (`WindowHomeHost`), so a helper's window is made and docked as Chief's is.
@MainActor
public protocol RemoteLayerWindowHost: AnyObject {
    var windowHomeStore: DaemonStore { get }
    func windowHomeRoom(_ window: String) -> ProfileID?
    func windowHomeClaim(_ workspace: String, window: String)
    func windowHomeHold(_ workspace: String, _ create: () async throws -> Bool?) async throws
    func windowHomeClose(_ workspace: String)
    func windowHomeWorkspace(_ id: String) -> WorkspaceModel?
    func windowHomeShow(_ workspace: String, in window: String)
    func windowHomeDock(_ tab: TabModel, _ anchor: PaneModel, _ respawn: SplitRespawn?, _ pinned: Bool,
                        _ done: @escaping @MainActor (Bool) -> Void)

    var helperWindowDaemon: any DaemonServiceEndpoint { get }
    /// The open windows, the active one first, and whether one is incognito: its workspaces end with it.
    var helperWindows: [String] { get }
    func helperWindowIsIncognito(_ window: String) -> Bool
    /// Makes workspace `key` with its first tab from `firstTab`; a failure closes it.
    func helperWindowCreate(_ key: WorkspaceKey, name: String, on connection: DaemonConnection,
                            firstTab: (WorkspaceMutationResult) async throws -> String) async throws -> String
    func helperWindowCreateFailed(_ workspace: String, _ error: any Error)
    /// The daemon's tab `id` shows the page prepared under `key`, not one read from its route.
    func helperWindowAdopt(_ id: String, key: String)
    /// Makes `tab`'s page, shown or not.
    func helperWindowLoad(_ tab: TabModel)
}

/// Helper apps that fill a window (`cmux helper open --full-window`): a workspace whose one tab is the helper's page in a
/// pinned dock column, as Chief's page is in Home (`WindowHomes`, `HomeDock`). Nothing else makes it one: the daemon keeps
/// the tree, so the row, its place and the panes beside it come back after a relaunch, and the tree says which workspaces
/// they are (`WorkspaceModel.windowHelperTab`). Each open makes its own row, in one window, as every workspace is; two
/// rows of one helper are two views of one helper process.
@MainActor
public final class RemoteLayerWindows {
    /// What the daemon must have: page tabs with a route, and a pinned dock that may hold a workspace's only tab.
    private static let needs: [DaemonCapability] = [.pageTabs, .pageTabRoute, .dockColumnRole, .pinnedDock, .pinnedDockAlone, .tabDrag]
    private static let page = InternalPageID(rawValue: "remote-layer")
    private static let origin = "cmux-next-helper-window"

    private enum Failure: Error, CustomStringConvertible {
        case notApplied, notDocked

        var description: String {
            switch self {
            case .notApplied: "the helper's workspace did not show in time"
            case .notDocked: "the helper's tab could not fill its workspace"
            }
        }
    }

    private let panes: RemoteLayerPanes
    private weak var host: (any RemoteLayerWindowHost)?
    /// The one pass at launch, and the restored tabs that may come to fill a window.
    private var launchPass: Task<Void, Never>?
    private var fillWaits: [String: Task<Void, Never>] = [:]
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-layer")

    public init(panes: RemoteLayerPanes, host: any RemoteLayerWindowHost) {
        self.panes = panes
        self.host = host
    }

    /// Opens admitted `source` as a row of its own, at the place new workspaces go, and answers its tab and workspace.
    /// `focus` shows it; else nothing the person sees changes but the row. `once` is the person's word on the card for
    /// this start. A step that fails leaves no row.
    public func open(_ source: RemoteLayerHelperSource, focus: Bool, once: RemoteLayerHelperSigner?) async -> [String: Any] {
        guard let host else { return ["error": "cmux is closing"] }
        let daemon = host.helperWindowDaemon
        guard let connection = daemon.connection else { return ["error": daemon.daemonConnectingMessage, "code": "not_connected"] }
        guard Self.needs.allSatisfy({ daemon.supports($0.rawValue) }) else {
            return ["error": "this cmux daemon cannot fill a window with a helper", "code": "unsupported"]
        }
        // A window that keeps its workspaces.
        guard let window = host.helperWindows.first(where: { !host.helperWindowIsIncognito($0) }) else { return RemoteLayerControlMethods.noPane(nil) }
        let tab = LocalPageTab.makeKey(Self.page), key = WorkspaceKey.generate(), id = key.rawValue
        panes.prepare(tab, source: source, once: once)
        let name = await Self.name(of: source)
        host.windowHomeClaim(id, window: window)
        do {
            try await host.windowHomeHold(id) {
                try await self.make(tab, in: key, named: name, window: window, host: host, connection: connection)
                return true
            }
        } catch {
            logger.error("helper window: \(String(describing: error), privacy: .public)")
            host.helperWindowCreateFailed(id, error)
            if host.windowHomeWorkspace(id) != nil { host.windowHomeClose(id) }
            panes.close(tab)
            return ["error": (error as? Failure)?.description ?? daemon.describeFailure(error), "code": "failed"]
        }
        // Its helper starts now, shown or not, as an open without focus starts one.
        if let made = host.windowHomeStore.workspace(id: id)?.windowHelperTab { host.helperWindowLoad(made) }
        if focus { host.windowHomeShow(id, in: window) }
        return ["tab": tab, "workspace": id]
    }

    /// The row's name: the app's, as the approval card and the list of helpers say it.
    static func name(of source: RemoteLayerHelperSource, appBundle: URL = Bundle.main.bundleURL) async -> String {
        guard case .launch(let path, _) = source else { return source.displayName }
        if path == RemoteLayerPanes.sample(in: appBundle).path { return RemoteLayerStrings.sampleName } // a bare executable
        return await RemoteLayerHelperLook.read(path: path).name
    }

    /// The workspace, its page tab and the pinned column, while the window waits for all three.
    private func make(_ tab: String, in key: WorkspaceKey, named name: String, window: String, host: any RemoteLayerWindowHost,
                      connection: DaemonConnection) async throws {
        let store = host.windowHomeStore, daemon = host.helperWindowDaemon
        // Born in its window's space, as a window's Home is.
        if let room = host.windowHomeRoom(window), let session = store.registryID {
            try await DaemonConnection.retryingLateReplies(PinWorkspaceRequest.command) {
                try await connection.pinWorkspace(session: session, key: key, to: room)
            }
        }
        let route = panes.route(for: tab)
        let id = try await host.helperWindowCreate(key, name: name, on: connection) { created in
            // One mutation id for every send: a tab the daemon made after the deadline replays.
            var request = NewConversationTabRequest(page: Self.page.rawValue, workspace: created.workspace, origin: Self.origin,
                                                    mutationID: UUID().uuidString.lowercased())
            request.route = route
            let reply = try await DaemonConnection.retryingLateReplies(NewConversationTabRequest.command) { try await connection.request(request) }
            guard let made = reply.tabResourceID?.rawValue else { throw Failure.notApplied }
            host.helperWindowAdopt(made, key: tab) // before anything shows the tab
            return made
        }
        _ = await daemon.appliedThroughReply(on: connection, after: "create helper window")
        guard let model = store.tab(id: id), let pane = store.pane(containing: model.surface) else { throw Failure.notApplied }
        let docked = await withCheckedContinuation { done in host.windowHomeDock(model, pane, nil, true) { done.resume(returning: $0) } }
        guard docked else { throw Failure.notDocked }
        _ = await daemon.appliedThroughReply(on: connection, after: "dock helper window")
    }

    /// Every full-window helper of this Mac's daemon starts with cmux, whichever workspace shows: once, when its tree
    /// first loads.
    public func startWithApp() {
        guard launchPass == nil else { return }
        // task-owner: launchPass; ends at the first live tree
        launchPass = Task { [weak self] in
            for await live in ObservationStream({ [weak self] in self?.host?.windowHomeStore.liveTabListRevision }) where live != nil {
                guard let host = self?.host else { return }
                for tab in host.windowHomeStore.workspaces.compactMap(\.windowHelperTab) { host.helperWindowLoad(tab) }
                return
            }
        }
    }

    /// Tab `key` is tab `id` of `store`. One that came back with its helper waiting starts by itself once it fills a
    /// window: a reopened workspace lists the tab before its pinned column, so this waits for the tree to say so. Only
    /// this Mac's own daemon names a program that starts here with no click.
    public func place(_ key: String, as id: String, in store: DaemonStore) {
        guard let own = host?.windowHomeStore else { return }
        panes.place(key, as: id, in: store, own: own)
        guard store === own, !ProvisionalTab.isProvisional(id) else { return }
        fillWaits.removeValue(forKey: key)?.cancel()
        guard panes.waitsForPerson(key) else { return }
        let fills: @MainActor @Sendable () -> Bool = { [weak store] in store?.workspace(holdingTab: id)?.windowHelperTab?.id == id }
        if fills() { return panes.startItself(key) }
        // task-owner: fillWaits; ends when the tab fills a window, moves to another key or closes
        fillWaits[key] = Task { [weak self] in
            for await filled in ObservationStream(fills) where filled {
                guard let self, !Task.isCancelled else { return }
                fillWaits[key] = nil
                panes.startItself(key)
                return
            }
        }
    }

    /// Tab `key` closed.
    public func close(_ key: String) {
        fillWaits.removeValue(forKey: key)?.cancel()
        panes.close(key)
    }
}
