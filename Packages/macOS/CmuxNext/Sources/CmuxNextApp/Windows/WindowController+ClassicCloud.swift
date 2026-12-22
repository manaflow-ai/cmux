import AppKit
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextPages

extension InternalPageID {
    /// The Cloud v1 pane: a paid Classic account's machines, apart from NEXT Cloud's page.
    static let cloudV1 = InternalPageID(rawValue: "cloud-v1")
}

/// The Cloud v1 pane's tab (``ClassicCloudHostingView``).
@MainActor
final class ClassicCloudPage: InternalPageProvider {
    private weak var services: AppServices?
    init(services: AppServices) { self.services = services }

    var page: InternalPageID { .cloudV1 }
    var title: String { ClassicCloudController.title }
    var symbol: String { "cloud" }
    var icon: IconName? { .cloud }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        guard let services else { return NSView() }
        let scope = window?.themeScope ?? .app
        return ClassicCloudHostingView(controller: services.classicCloud(in: window?.state), tokens: { [weak scope] in scope?.tokens ?? ThemeScope.app.tokens })
    }
}

extension AppServices {
    /// The Classic machines' actions for the window of `state` (the active one when nil).
    func classicCloud(in state: WindowState?) -> ClassicCloudController {
        let shown: () -> WindowState? = { [weak self, weak state] in state ?? self?.windows.active?.state }
        return ClassicCloudController(inventory: machines.classicInventory, host: .init(
            window: { [weak self] in shown().flatMap { self?.windows.controller(for: $0.id)?.window } },
            currentMachine: { shown()?.machineID },
            show: { [weak self] id in shown().map { self?.windows.show(workspaceID: id, in: $0, from: .thisWindow) } },
            createWorkspace: { [weak self] daemon in
                guard let self else { throw CancellationError() }
                return try await windows.createWorkspace(WorkspaceSpawn(), on: daemon, into: shown()?.id)
            },
            errorText: { ($0 as? AgentPaneCloudMachines.ClassicRefusal)?.message ?? CloudStrings.errorText($0) },
            nextCloudOpen: { AgentPaneCloudEnvironmentsFlag.cloudReleased }))
    }
}

extension WindowController {
    /// The sidebar's cloud button: there only for a paid Classic account, and it opens the Cloud v1 pane in the right dock.
    func installCloudV1Button() {
        let button = sidebar.container.sidebarView.cloudV1
        button.onPress = { [weak self] in self?.toggleClassicCloudDock() }
        // task-owner: this window's button; it ends with the button or the services.
        Task { [weak button, weak services] in
            guard let inventory = services?.machines.classicInventory else { return }
            for await entitled in ObservationStream({ inventory.isClassicEntitled }) {
                guard let button else { return }
                button.isAvailable = entitled
            }
        }
    }

    /// Shows the right dock on its Cloud v1 tab; pressed again while that tab shows, it hides the dock.
    func toggleClassicCloudDock() {
        guard LayoutTunables.dockedWorkspaces.value else { _ = services.pages.show(.cloudV1, in: self, focus: true); return }
        let shown = frameDocks.dock(at: .right)?.hidden == false
        if shown, let open = cloudV1Tab, dockPane(for: open.pane)?.selectedTab?.id == open.tab.id {
            toggleDock(.right, cwd: nil)
            return
        }
        let work = shown ? nil : toggleDock(.right, cwd: nil)
        // task-owner: one press; a new dock's pane arrives with the daemon's reply and mounts, bounded below.
        Task { [weak self] in
            _ = await work?.value
            await ObservationDeadline(owner: "classic-cloud.dock").until({ [weak self] in
                guard let self else { return true }
                _ = services.paneMounts.generation
                return dockPanes.contains { self.dockPane(for: $0) != nil }
            }, limit: .seconds(10))
            self?.openCloudV1Tab()
        }
    }

    private var dockPanes: [PaneModel] {
        frameDocks.dock(at: .right).flatMap { services.workspace(id: $0.workspace) }?.screens.flatMap(\.panes) ?? []
    }

    private var cloudV1Tab: (pane: PaneModel, tab: TabModel)? {
        for pane in dockPanes {
            if let tab = pane.tabs.first(where: { $0.page == InternalPageID.cloudV1.rawValue }) { return (pane, tab) }
        }
        return nil
    }

    /// The right dock's controller of `pane`: a docked workspace draws while another one is the window's content.
    private func dockPane(for pane: PaneModel) -> PaneController? {
        mountedContents.lazy.compactMap { $0.controller(for: pane) }.first
    }

    private func openCloudV1Tab() {
        if let open = cloudV1Tab {
            if let controller = dockPane(for: open.pane) { services.pages.reveal(open.tab.id, in: controller) }
        } else if let pane = dockPanes.first {
            _ = services.pages.openStoreTab(.cloudV1, in: pane, of: services.daemon(for: pane), services: services, controller: dockPane(for: pane),
                                            window: self, focus: true)
        } else {
            _ = services.pages.show(.cloudV1, in: self, focus: true) // no dock came: the pane still opens
        }
    }
}
