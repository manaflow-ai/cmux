import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextRemoteLayerPane
import Foundation

/// A helper app that fills a window (`cmux helper open --full-window`): a workspace whose one tab is the helper's page
/// in a pinned dock column, as Chief's page is in Home (`WindowHomes`, `HomeDock`). Nothing else makes it one: the
/// daemon keeps the tree, so the row, its place and the panes beside it come back after a relaunch, and the tree says
/// which workspaces they are (`WorkspaceModel.windowHelperTab`). Each open makes its own row, in one window, as every
/// workspace is; two rows of one helper are two views of one helper process.
enum HelperWindows {
    /// What the daemon must have: page tabs with a route, and a pinned dock that may hold a workspace's only tab.
    static let needs: [DaemonCapability] = [.pageTabs, .pageTabRoute, .dockColumnRole, .pinnedDock, .pinnedDockAlone, .tabDrag]
    static let origin = "cmux-next-helper-window"

    enum Failure: Error, CustomStringConvertible {
        case notApplied, notDocked

        var description: String {
            switch self {
            case .notApplied: "the helper's workspace did not show in time"
            case .notDocked: "the helper's tab could not fill its workspace"
            }
        }
    }

    /// Opens admitted `source` as a row of its own, at the place new workspaces go, and answers its tab and workspace.
    /// `focus` shows it; else nothing the person sees changes but the row. `once` is the person's word on the card for
    /// this start. A step that fails leaves no row.
    static func open(_ source: RemoteLayerHelperSource, focus: Bool, once: RemoteLayerHelperSigner?, page: RemoteLayerPageService,
                     services: AppServices) async -> [String: Any] {
        let daemon = services.daemon, windows = services.windows
        guard let connection = daemon.connection else { return ["error": daemon.daemonConnectingMessage, "code": "not_connected"] }
        guard needs.allSatisfy({ daemon.supports($0.rawValue) }) else {
            return ["error": "this cmux daemon cannot fill a window with a helper", "code": "unsupported"]
        }
        // An incognito window's workspaces end with it: a helper's row goes to a window that keeps its own.
        guard let window = ([windows.active].compactMap { $0 } + windows.controllersActingFirst).first(where: { !windows.isIncognito(window: $0.state.id) })
        else { return RemoteLayerControlMethods.noPane(nil) }
        let tab = LocalPageTab.makeKey(.remoteLayer), key = WorkspaceKey.generate(), id = key.rawValue
        page.panes.prepare(tab, source: source, once: once)
        // The creation runs over several turns: each of them keeps the caller's word about the person's view.
        return await ActionRunScope.$current.withValue(ActionRunScope(origin: ActionRunScope.current?.origin ?? .cli, allowsViewChange: focus)) {
            let name = await name(of: source)
            services.windowHomeClaim(id, window: window.state.id)
            do {
                try await services.windowHomeHold(id) {
                    try await make(tab, in: key, named: name, window: window, page: page, services: services, connection: connection)
                    return true
                }
            } catch {
                daemon.logger.error("helper window: \(String(describing: error), privacy: .public)")
                _ = windows.createFailed(id, error)
                if services.workspace(id: id) != nil { services.windowHomeClose(id) }
                page.panes.close(tab)
                return ["error": (error as? Failure)?.description ?? daemon.describeFailure(error), "code": "failed"]
            }
            // Its helper starts now, shown or not, as an open without focus starts one.
            page.start(filling: id, services: services)
            if focus {
                window.leaveTopPage()
                windows.show(workspaceID: id, inWindow: window.state.id)
            }
            return ["tab": tab, "workspace": id]
        }
    }

    /// The row's name: the app's, as the approval card and the list of helpers say it.
    private static func name(of source: RemoteLayerHelperSource) async -> String {
        guard case .launch(let path, _) = source else { return source.displayName }
        return await RemoteLayerHelperLook.read(path: path).name
    }

    /// The workspace, its page tab and the pinned column, while the window waits for all three (`FirstTabHold`).
    private static func make(_ tab: String, in key: WorkspaceKey, named name: String, window: WindowController, page: RemoteLayerPageService,
                             services: AppServices, connection: DaemonConnection) async throws {
        let daemon = services.daemon, store = daemon.store
        // Born in its window's space, as a window's Home is.
        if let room = services.windowHomeRoom(window.state.id), let session = store.registryID {
            try await DaemonConnection.retryingLateReplies(PinWorkspaceRequest.command) {
                try await connection.pinWorkspace(session: session, key: key, to: room)
            }
        }
        let id = try await WorkspaceCreation.createWithFirstTab(key, name: name, nameSource: .user, on: connection, repair: services.emptyWorkspaces) { created in
            // One mutation id for every send: a tab the daemon made after the deadline replays.
            var request = NewConversationTabRequest(page: InternalPageID.remoteLayer.rawValue, workspace: created.workspace, origin: origin,
                                                    mutationID: UUID().uuidString.lowercased())
            request.route = page.panes.route(for: tab)
            let reply = try await DaemonConnection.retryingLateReplies(NewConversationTabRequest.command) { try await connection.request(request) }
            guard let made = reply.tabResourceID?.rawValue else { throw Failure.notApplied }
            // Before anything shows the tab: its page is the one prepared, not one read from its route.
            services.pages.adopt(made, key: tab, in: store)
            return made
        }
        _ = await daemon.appliedThroughReply(on: connection, after: "create helper window")
        guard let model = store.tab(id: id), let pane = store.pane(containing: model.surface) else { throw Failure.notApplied }
        let docked = await withCheckedContinuation { done in services.windowHomeDock(model, pane, nil, true) { done.resume(returning: $0) } }
        guard docked else { throw Failure.notDocked }
        _ = await daemon.appliedThroughReply(on: connection, after: "dock helper window")
    }
}

extension RemoteLayerPageService {
    /// Makes the page of the helper that fills workspace `id`, so its helper runs before the person first shows it.
    func start(filling id: String, services: AppServices) {
        let store = services.daemon.store
        guard let tab = store.workspace(id: id)?.windowHelperTab else { return }
        _ = services.pages.view(forStoreTab: tab, in: store, local: true, window: nil)
    }

    /// Every full-window helper of this Mac's daemon starts with cmux, whichever workspace shows: once, when its tree
    /// first loads.
    func startWithApp(_ services: AppServices) {
        guard launchPass == nil else { return }
        // task-owner: launchPass; ends at the first live tree
        launchPass = Task { [weak self, weak services] in
            for await live in ObservationStream({ [weak services] in services?.daemon.store.liveTabListRevision }) where live != nil {
                guard let self, let services else { return }
                for workspace in services.daemon.store.workspaces where workspace.windowHelperTab != nil { start(filling: workspace.id, services: services) }
                return
            }
        }
    }

    /// Store tab `id` came back with its helper waiting: it starts by itself once it fills a window. A reopened
    /// workspace lists the tab before its pinned column, so this waits for the tree to say so.
    func startOnceFilling(_ key: String, tab id: String, in store: DaemonStore) {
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
}
