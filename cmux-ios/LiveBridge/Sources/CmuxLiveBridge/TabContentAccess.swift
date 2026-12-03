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
