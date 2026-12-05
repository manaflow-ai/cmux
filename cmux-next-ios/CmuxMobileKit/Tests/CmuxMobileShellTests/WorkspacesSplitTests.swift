import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

#if os(iOS)
import UIKit

/// The Workspaces tab in the `wide` layout (iPhone Duo's inner display): the list stays beside the
/// open workspace, so the tab bar (Home with Chief, Settings) and the Teams drawer's edge pan stay
/// too. In the `phone` layout an open workspace is pushed over the list and hides both, as before.
@MainActor @Suite(.serialized) struct WorkspacesSplitTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "WorkspacesSplitTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }), feedEnabled: false)
    }

    func openWorkspace(_ shell: ShellModel) throws {
        let workspace = try #require(shell.store.workspaces.first)
        shell.tab = .workspaces
        shell.workspacesPath = [workspace]
    }

    @Test func aPushedWorkspaceHidesTheTabBarAndTheDrawerPan() throws {
        let shell = makeShell()
        try openWorkspace(shell)
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
        #expect(!shell.sidebar.allowsInteractiveOpen)
    }

    @Test func aWorkspaceBesideTheListKeepsTheTabBarAndTheDrawerPan() throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        #expect(shell.showsTabBar(on: .workspaces, layout: .wide))
        #expect(shell.sidebar.allowsInteractiveOpen)
    }

    /// A fold (wide to phone) with a workspace open pushes it over the list: the bar and the pan
    /// go, and the workspace stays open. An unfold brings them back.
    @Test func foldingAndUnfoldingKeepTheOpenWorkspace() throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        let open = shell.workspacesPath
        shell.workspacesSplit = false
        #expect(shell.workspacesPath == open)
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
        #expect(!shell.sidebar.allowsInteractiveOpen)
        shell.workspacesSplit = true
        #expect(shell.workspacesPath == open)
        #expect(shell.showsTabBar(on: .workspaces, layout: .wide))
        #expect(shell.sidebar.allowsInteractiveOpen)
    }

    /// The bar follows the layout the Workspaces container is built from, in the same update, not
    /// the shell's copy of it, which ShellTabs sets an update later. The update that swaps the
    /// split view for the stack, with the workspace pushed, hides the bar too; it is never shown
    /// over the pushed workspace for one update and then hidden.
    @Test func theTabBarMovesInTheUpdateThatSwapsTheContainer() throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        // The fold's first update: the layout is phone, the shell's copy still says split.
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.workspacesSplit = false
        // The unfold's first update: the layout is wide, the shell's copy still says stack.
        #expect(shell.showsTabBar(on: .workspaces, layout: .wide))
    }

    /// The phone layout's stack never drops a page it has not shown. iPhone Duo's fold builds it
    /// with the open workspace pushed, and SwiftUI sometimes wrote an empty path before the page
    /// was ever on screen (about 1 fold in 10). That write is refused and the stack is handed the
    /// path again. Once the page has shown, going back closes it as before.
    @Test func theStackNeverDropsAPageItHasNotShown() throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        let open = shell.workspacesPath
        shell.workspacesSplit = false
        let sync = shell.workspacesStackSync
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath == open, "the fold's stack never showed the page: it stays open")
        #expect(shell.workspacesStackSync == sync + 1, "the stack is handed the path again")
        shell.workspacesStackShowed(open[0].id)
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath.isEmpty, "shown, going back closes it")
    }

    /// On an iPhone a page shows as it is pushed. Going back from it closes it, and going back to
    /// the list from a page pushed over another closes both, though the one under was never seen.
    @Test func goingBackFromAShownPageClosesIt() throws {
        let shell = makeShell()
        let two = Array(shell.store.workspaces.prefix(2))
        try #require(two.count == 2)
        shell.tab = .workspaces
        shell.workspacesPath = two
        shell.workspacesStackShowed(two[1].id)
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath.isEmpty)
        shell.workspacesPath = [two[0]]
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath == [two[0]], "reopened, a page counts as shown only once it appears again")
    }

    /// What one stack showed counts for nothing in the next: unfolding drops it.
    @Test func anUnfoldForgetsWhatTheStackShowed() throws {
        let shell = makeShell()
        try openWorkspace(shell)
        shell.workspacesStackShowed(shell.workspacesPath[0].id)
        shell.workspacesSplit = true
        shell.workspacesSplit = false
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath.count == 1)
    }

    /// Unfolding never opens the Teams drawer by itself (coder/xum#7431's bug: every fold opened
    /// its drawer over the chat).
    @Test func changingLayoutNeverOpensTheTeamsDrawer() {
        let shell = makeShell()
        shell.workspacesSplit = true
        shell.workspacesSplit = false
        shell.workspacesSplit = true
        #expect(!shell.sidebar.isOpen)
    }

    /// The tab bar enforcers in `controller`'s tree, with their tab bar controller.
    func enforcers(in controller: UIViewController) -> [TabBarVisibilityEnforcer.Controller] {
        var found: [TabBarVisibilityEnforcer.Controller] = []
        var queue = [controller]
        while let next = queue.popLast() {
            if let enforcer = next as? TabBarVisibilityEnforcer.Controller { found.append(enforcer) }
            queue.append(contentsOf: next.children)
            if let presented = next.presentedViewController { queue.append(presented) }
        }
        return found
    }

    /// The real tab view with a workspace open, folded and unfolded by its size classes, as
    /// iPhone Duo's displays give them: the split becomes a stack with the workspace pushed, which
    /// hides the tab bar, and back; the workspace stays open through both.
    @Test func foldingAndUnfoldingKeepTheWorkspaceAndMoveTheTabBar() async throws {
        let shell = makeShell()
        try openWorkspace(shell)
        let host = UIHostingController(rootView: ShellTabs(shell: shell))
        func layout(_ wide: Bool) {
            host.traitOverrides.horizontalSizeClass = wide ? .regular : .compact
            host.traitOverrides.verticalSizeClass = .regular
        }
        layout(true)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func settle(until done: () -> Bool) async throws {
            for _ in 0..<300 where !done() {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10)) // test: lets SwiftUI's update and the enforcer's next turn run
            }
        }
        try await settle { shell.workspacesSplit && !enforcers(in: host).isEmpty }
        #expect(shell.workspacesSplit)
        let tabs = try #require(enforcers(in: host).first?.tabBarController)
        #expect(!tabs.isTabBarHidden, "beside the list, the bar stays")

        layout(false)
        try await settle { tabs.isTabBarHidden }
        #expect(tabs.isTabBarHidden, "folded, the workspace is pushed over the list and hides the bar")
        #expect(shell.workspacesPath.count == 1, "the workspace stays open folded")

        layout(true)
        try await settle { !tabs.isTabBarHidden }
        #expect(!tabs.isTabBarHidden, "unfolded, the workspace is beside the list and the bar is back")
        #expect(shell.workspacesPath.count == 1, "the workspace stays open unfolded")
    }
}
#endif
