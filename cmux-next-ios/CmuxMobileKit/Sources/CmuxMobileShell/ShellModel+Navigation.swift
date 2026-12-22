#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSettings
import SwiftUI

/// One step of a move the app makes on its own.
enum ShellNavigationStep {
    /// Select a root tab.
    case tab(RootTab)
    /// Workspaces shows exactly `path`. A page already up is replaced in place and built again
    /// (`rebuild`: also when it is the same page, so it opens again on the tab just asked for).
    case workspaces([Workspace], rebuild: Bool)
    /// Workspaces shows `workspace`'s page, at `tabID` when one is named (a link, a tapped
    /// notification, a Feed item), decided from the pages in the stack when this step runs
    /// (``ShellModel/placeWorkspacePage(_:tabID:)``): its page already up stays and shows the tab.
    case workspacePage(Workspace, tabID: String?)
    case chief(NavigationPath)
    case feed([AgentChatDestination])
    case settings([SettingsRoute])

    /// The tab a path step belongs to; nil for a tab step.
    var pathTab: RootTab? {
        switch self {
        case .tab: nil
        case .workspaces, .workspacePage: .workspaces
        case .chief: .chief
        case .feed: .feed
        case .settings: .settings
        }
    }
}

/// The steps waiting to run, one at a time, in order.
@MainActor
final class ShellNavigator {
    var queue: [ShellNavigationStep] = []
    var running = false
    /// Who waits for the last step (``ShellModel/navigationEnded()``).
    fileprivate var waiting: [CheckedContinuation<Void, Never>] = []

    fileprivate func ended() {
        let waiting = waiting
        self.waiting = []
        for one in waiting { one.resume() }
    }
}

extension ShellModel {
    /// Code that moves the shell (a cmux link, a tapped notification, the launch restore, New
    /// Task, the Feed's terminal events, Open in New Workspace, Message Chief) moves it here, never
    /// by setting a tab and its stack's path in one update.
    ///
    /// Aziz, 2026-12-04: the app opened a workspace on its own (a relaunch's restore) and after
    /// Back the Workspaces list had no navigation bar. A tab selected and a page pushed in one
    /// update made the stack with the page already on it, its root never shown; a page replaced
    /// by an empty path and a new one on the next turn pushed while the pop still ran. So each
    /// step runs on the main actor once the step before it is drawn and no push or pop runs
    /// (``NavigationTransitions/afterTransitions(_:)``): the tab first, then its stack. A path step
    /// whose tab the person left meanwhile is dropped (they went elsewhere). With nothing on
    /// screen (a unit test) the steps run at once.
    func navigate(_ steps: [ShellNavigationStep]) {
        navigator.queue.append(contentsOf: steps)
        runNavigation()
    }

    /// Opens a conversation from the Chief tab (New Message, the "…" menu, a composer's Forward):
    /// the main Chief is the tab's root, so it comes back to the root; any other is pushed over it.
    func openInChief(_ route: HomeConversationRoute) {
        switch ChiefTabStep.make(route, primary: ChiefSources.shared.primaryPlace) {
        case let .root(focusesComposer):
            if focusesComposer { ChiefSources.shared.primary.openComposer(with: "") }
            if !chiefPath.isEmpty { navigate([.chief(NavigationPath())]) }
        case let .chief(chief): chiefPath.append(chief)
        case let .agent(destination): chiefPath.append(destination)
        case let .mac(conversation): chiefPath.append(conversation)
        case let .cloud(conversation): chiefPath.append(conversation)
        case .none: break
        }
    }

    /// Opens `workspace` on Workspaces as code does: the tab, then the page (an open page is replaced in place).
    func route(toWorkspace workspace: Workspace) {
        navigate([.tab(.workspaces), .workspaces([workspace], rebuild: true)])
    }

    /// Returns once every step asked for so far has run; at once when none waits. The last step says so: a
    /// loop on ``NavigationTransitions/afterTransitions(_:)`` never let go of the main thread between a tab
    /// switch and a Settings page, whose stack that does not track (it answers at once then).
    func navigationEnded() async {
        guard navigator.running || !navigator.queue.isEmpty else { return }
        await withCheckedContinuation { navigator.waiting.append($0) }
    }

    private func runNavigation() {
        guard !navigator.running, !navigator.queue.isEmpty else { return }
        navigator.running = true
        NavigationTransitions.shared.afterTransitions { [weak self] in
            guard let self else { return }
            self.navigator.running = false
            if !self.navigator.queue.isEmpty {
                self.apply(self.navigator.queue.removeFirst())
                self.runNavigation()
            }
            if !self.navigator.running { self.navigator.ended() }
        }
    }

    private func apply(_ step: ShellNavigationStep) {
        if let pathTab = step.pathTab, tab != pathTab {
            // The person (or a later move) went to another tab while this waited.
            return
        }
        switch step {
        case .tab(let target):
            if tab != target { tab = target }
        case .workspaces(let path, let rebuild):
            guard workspacesPath != path || rebuild else { return }
            // A page on screen is replaced in place, in one change of the path, and built again
            // (its identity is `workspacePage`), so the same workspace opens on the tab just asked
            // for and another one never keeps the old one's tabs. Never an empty path and a push
            // after it: on a busy phone that push met the pop, and the stack kept an empty page
            // under UIKit's Back while the path stayed empty (t13 L1, 2026-12-05: a link from a
            // terminal page left a black page that never filled in; WorkspaceOverPageTests,
            // LinkOverOpenWorkspaceUITests).
            if !workspacesPath.isEmpty, !path.isEmpty { workspacePage &+= 1 }
            workspacesPath = path
        case .workspacePage(let workspace, let tabID):
            placeWorkspacePage(workspace, tabID: tabID)
        case .chief(let path):
            chiefPath = path
        case .feed(let path):
            feedPath = path
        case .settings(let path):
            settingsPath = path
        }
    }
}
#endif
