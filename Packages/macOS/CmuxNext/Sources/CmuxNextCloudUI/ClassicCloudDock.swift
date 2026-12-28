import CmuxNextActions
package import CmuxNextDaemon
package import CmuxNextDaemonService
import CmuxNextLayout
package import CmuxNextPages
import CmuxNextWakeups
import Foundation

extension InternalPageID {
    /// The Cloud v1 pane: a paid Classic account's machines, apart from NEXT Cloud's page.
    package static let cloudV1 = InternalPageID(rawValue: "cloud-v1")
}

/// The right dock's Cloud v1 tab, which the sidebar's cloud button toggles.
@MainActor
package final class ClassicCloudDock {
    /// What only the App has, for one window.
    package struct Host {
        /// The window, while it is open.
        package var frame: @MainActor () -> (any WindowDockFrame)?
        package var workspace: @MainActor (_ id: String) -> WorkspaceModel?
        /// The selected tab of `pane`; nil while the window has not laid the pane out.
        package var selectedTab: @MainActor (PaneModel) -> TabModel?
        /// Whether the window has laid `pane` out, observed.
        package var isMounted: @MainActor (PaneModel) -> Bool
        package var select: @MainActor (_ tab: String, PaneModel) -> Void
        /// Opens the Cloud v1 tab in `pane`, selected.
        package var openTab: @MainActor (PaneModel) -> Void
        /// Runs `body` as the first tab of empty workspace `key` (`EmptyWorkspaceRepair.fillFirstTab`).
        package var fillFirstTab: @MainActor (_ key: WorkspaceKey, _ body: () async throws -> Void) async throws -> Void
        /// Shows the page outside a dock (`layout.dockedWorkspaces` off, or no dock came).
        package var showPage: @MainActor () -> Void

        package init(frame: @escaping @MainActor () -> (any WindowDockFrame)?, workspace: @escaping @MainActor (String) -> WorkspaceModel?,
                     selectedTab: @escaping @MainActor (PaneModel) -> TabModel?, isMounted: @escaping @MainActor (PaneModel) -> Bool,
                     select: @escaping @MainActor (String, PaneModel) -> Void, openTab: @escaping @MainActor (PaneModel) -> Void,
                     fillFirstTab: @escaping @MainActor (WorkspaceKey, () async throws -> Void) async throws -> Void,
                     showPage: @escaping @MainActor () -> Void) {
            (self.frame, self.workspace, self.selectedTab, self.isMounted) = (frame, workspace, selectedTab, isMounted)
            (self.select, self.openTab, self.fillFirstTab, self.showPage) = (select, openTab, fillFirstTab, showPage)
        }
    }

    private let daemon: DaemonService
    private let host: Host
    /// The press still opening the tab: another one meanwhile would open a second tab.
    private var opening: Task<Void, Never>?

    package init(daemon: DaemonService, host: Host) { (self.daemon, self.host) = (daemon, host) }

    /// Shows the right dock on its Cloud v1 tab; pressed again while that tab shows, it hides the dock.
    package func toggle() {
        guard opening == nil, let frame = host.frame() else { return }
        guard LayoutTunables.dockedWorkspaces.value else { return host.showPage() }
        let shown = frame.frameDocks.dock(at: .right)?.hidden == false
        if shown, let open = openTab, host.selectedTab(open.pane)?.id == open.tab.id {
            frame.toggleDock(.right, cwd: nil)
            return
        }
        let work = shown ? nil : frame.toggleDock(.right, cwd: nil)
        // task-owner: this dock, one press at a time; a new dock's workspace arrives with the daemon's reply and mounts, bounded below.
        opening = Task { [self] in
            defer { opening = nil }
            _ = await work?.value
            await ObservationDeadline(owner: "classic-cloud.dock").until({
                self.host.frame() == nil || self.workspace != nil && (self.panes.isEmpty || self.panes.contains(where: self.host.isMounted))
            }, limit: .seconds(10))
            if host.frame() != nil { await showTab() }
        }
    }

    private var workspace: WorkspaceModel? { host.frame()?.frameDocks.dock(at: .right).flatMap { host.workspace($0.workspace) } }
    private var panes: [PaneModel] { workspace?.screens.flatMap(\.panes) ?? [] }

    private var openTab: (pane: PaneModel, tab: TabModel)? {
        for pane in panes {
            if let tab = pane.tabs.first(where: { $0.page == InternalPageID.cloudV1.rawValue }) { return (pane, tab) }
        }
        return nil
    }

    private func showTab() async {
        if let open = openTab { return host.select(open.tab.id, open.pane) }
        if let pane = panes.first { return host.openTab(pane) }
        guard let workspace, let key = workspace.key, let connection = daemon.connection else { return host.showPage() }
        // A new dock is an empty workspace with no pane: the daemon makes its first pane around this tab.
        let request = NewConversationTabRequest(page: InternalPageID.cloudV1.rawValue, workspace: workspace.handle, origin: "cmux-next-dock", mutationID: UUID().uuidString)
        do { try await host.fillFirstTab(key) { _ = try await connection.request(request) } } catch {
            daemon.logger.error("Cloud v1 tab in an empty dock failed: \(String(describing: error), privacy: .public)")
        }
    }
}
