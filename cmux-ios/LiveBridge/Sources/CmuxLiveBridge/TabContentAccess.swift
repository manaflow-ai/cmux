import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel

/// What a tab's content needs of the old layer: the door from the `CmuxLiveTabContent` target
/// (the terminal renderer, later the browser stream and the agent chat) to the old store and the
/// old live coordinator, and the one place that says how a tab of the new app is named there.
///
/// `package` access: only the targets of this package see it. One per signed-in account
/// (`LiveAccount.tabContent`); `LiveAppEnvironment.tabContent` is the signed-in account's.
///
/// The ids it relies on (the live `WorkspaceTabs` adapter keeps them true):
/// - `WorkspaceTab.id` is the old layer's tab id, unchanged (a terminal's `s<surface>`);
/// - `Workspace.macID` is the old layer's Mac id, and `Workspace.id` is `<macID>/<old workspace id>`.
@MainActor
package final class TabContentAccess {
    /// The old app's store: Macs, link states, workspaces as each Mac last listed them.
    package let store: AppStore
    /// The old live coordinator: a link and a session per Mac. Nil for the App Review demo
    /// account, whose Macs are made up.
    package let coordinator: LiveCoordinator?
    package let accountID: String
    /// The App Review demo account: its terminals are the scripted shell, in every build.
    package let isReviewDemo: Bool

    /// A terminal tab as the old layer names it. Tab ids repeat across Macs, so every call into
    /// the old layer names the Mac too.
    package struct OldTerminal: Hashable, Sendable {
        package let macID: String
        package let tabID: String
    }

    /// The old per-Mac backend for what a tab's content asks its Mac to change (Restart Shell Here).
    private lazy var backend = coordinator.map { MultiMacWorkspaceBackend(coordinator: $0) }

    private var outputObservers: [(owner: WeakOwner, handler: @MainActor (String?, String) -> Void)] = []

    private struct WeakOwner {
        weak var object: AnyObject?
    }

    init(store: AppStore, coordinator: LiveCoordinator?, accountID: String, isReviewDemo: Bool) {
        self.store = store
        self.coordinator = coordinator
        self.accountID = accountID
        self.isReviewDemo = isReviewDemo
        // The old layer has one slot for "a terminal drew output"; this object owns it and hands
        // the news on to whoever asked (`observeOutput`).
        coordinator?.onTerminalOutput = { [weak self] tabID, macID in self?.heardOutput(tabID: tabID, macID: macID) }
    }

    /// The old layer's name of a tab of `workspace`.
    package func terminal(_ id: CmuxDomain.WorkspaceTab.ID, in workspace: CmuxDomain.Workspace) -> OldTerminal {
        OldTerminal(macID: workspace.macID, tabID: id)
    }

    /// The old layer's own value of a tab, as its Mac last listed it. Nil once the tab is gone.
    package func oldTab(_ id: CmuxDomain.WorkspaceTab.ID, in workspace: CmuxDomain.Workspace) -> CmuxMobileModel.WorkspaceTab? {
        store.workspaces.first { WorkspaceMapping.id($0) == workspace.id }?.tabs.first { $0.id == id }
    }

    /// Whether this phone may change the tabs of `workspace` on its Mac (the Mac's own answer).
    package func canEditTabs(in workspace: CmuxDomain.Workspace) -> Bool {
        backend?.canEditTabs(on: workspace.macID) ?? false
    }

    /// The Mac's Restart Shell Here, for a terminal tab whose shell ended: the Mac starts the
    /// tab's shell again, and the tab is live once the Mac lists it so. Nil: the Mac took it.
    /// Otherwise why not, in the old layer's words for a person.
    package func restartShell(_ id: CmuxDomain.WorkspaceTab.ID, in workspace: CmuxDomain.Workspace) async -> String? {
        guard let backend, let old = store.workspaces.first(where: { WorkspaceMapping.id($0) == workspace.id }),
              let tab = old.tabs.first(where: { $0.id == id }) else {
            return "not connected"
        }
        do {
            try await backend.restartShell(tab, in: old)
            return nil
        } catch {
            return CmuxMobileModel.UserFacingError.message(error)
        }
    }

    /// `handler` hears each terminal a Mac says drew output (its old tab id and its Mac's id; a
    /// nil tab: any terminal of that Mac may have, its event stream started again) for as long as
    /// `owner` lives. One handler per owner.
    package func observeOutput(_ owner: AnyObject, _ handler: @escaping @MainActor (_ tabID: String?, _ macID: String) -> Void) {
        outputObservers.removeAll { $0.owner.object == nil || $0.owner.object === owner }
        outputObservers.append((WeakOwner(object: owner), handler))
    }

    private func heardOutput(tabID: String?, macID: String) {
        outputObservers.removeAll { $0.owner.object == nil }
        for observer in outputObservers { observer.handler(tabID, macID) }
    }
}
