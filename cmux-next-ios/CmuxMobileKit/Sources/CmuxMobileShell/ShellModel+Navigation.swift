#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSettings
import SwiftUI

/// One step of a move the app makes on its own.
enum ShellNavigationStep {
    /// Select a root tab.
    case tab(RootTab)
    /// Workspaces shows exactly `path`. A different page already up goes first and the path is
    /// pushed once that pop has ended (`rebuild`: also when it is the same page, so it opens again
    /// on the tab just asked for).
    case workspaces([Workspace], rebuild: Bool)
    case home(NavigationPath)
    case feed([AgentChatDestination])
    case settings([SettingsRoute])

    /// The tab a path step belongs to; nil for a tab step.
    var pathTab: RootTab? {
        switch self {
        case .tab: nil
        case .workspaces: .workspaces
        case .home: .home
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

    /// Opens `workspace` on Workspaces as code does: the tab, then the page (an open page goes first).
    func route(toWorkspace workspace: Workspace) {
        navigate([.tab(.workspaces), .workspaces([workspace], rebuild: true)])
    }

    private func runNavigation() {
        guard !navigator.running, !navigator.queue.isEmpty else { return }
        navigator.running = true
        NavigationTransitions.shared.afterTransitions { [weak self] in
            guard let self else { return }
            self.navigator.running = false
            guard !self.navigator.queue.isEmpty else { return }
            self.apply(self.navigator.queue.removeFirst())
            self.runNavigation()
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
            if !workspacesPath.isEmpty, !path.isEmpty {
                // The page on screen goes first; the new one is pushed once its pop has ended.
                workspacesPath = []
                navigator.queue.insert(.workspaces(path, rebuild: false), at: 0)
            } else {
                workspacesPath = path
            }
        case .home(let path):
            homePath = path
        case .feed(let path):
            feedPath = path
        case .settings(let path):
            settingsPath = path
        }
    }
}
#endif
