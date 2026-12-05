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
        #expect(!shell.showsTabBar(on: .workspaces))
        #expect(!shell.sidebar.allowsInteractiveOpen)
    }

    @Test func aWorkspaceBesideTheListKeepsTheTabBarAndTheDrawerPan() throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        #expect(shell.showsTabBar(on: .workspaces))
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
        #expect(!shell.showsTabBar(on: .workspaces))
        #expect(!shell.sidebar.allowsInteractiveOpen)
        shell.workspacesSplit = true
        #expect(shell.workspacesPath == open)
        #expect(shell.showsTabBar(on: .workspaces))
        #expect(shell.sidebar.allowsInteractiveOpen)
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

    /// Every page in `controller`'s tree.
    func pages(in controller: UIViewController) -> [UIViewController] {
        var found: [UIViewController] = []
        var queue = [controller]
        while let next = queue.popLast() {
            found.append(next)
            queue.append(contentsOf: next.children)
        }
        return found
    }

    /// The bar buttons a page declares.
    func barItemCount(_ page: UIViewController) -> Int {
        let item = page.navigationItem
        let groups = item.leadingItemGroups + item.centerItemGroups + item.trailingItemGroups
        return (item.leftBarButtonItems ?? []).count + (item.rightBarButtonItems ?? []).count
            + groups.reduce(0) { $0 + $1.barButtonItems.count }
    }

    /// iPhone Duo folding: UIKit collapses the split view before SwiftUI replaces it with the stack,
    /// and the cover display's floating bar takes the bar buttons of the column the collapse puts
    /// on top. With a workspace open that is the workspace, never the list: the floating bar took
    /// the list's three buttons and kept them, empty, under the workspace's composer.
    @Test func collapsingTheSplitKeepsTheOpenWorkspaceOnTop() async throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        // The split as the inner display has it; only UIKit's traits turn compact below, as the
        // fold does before SwiftUI's update.
        let host = UIHostingController(rootView: WorkspacesScreen(shell: shell)
            .environment(\.horizontalSizeClass, .regular)
            .environment(\.verticalSizeClass, .regular))
        host.traitOverrides.horizontalSizeClass = .regular
        host.traitOverrides.verticalSizeClass = .regular
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func settle(until done: () -> Bool) async throws {
            for _ in 0..<300 where !done() {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10)) // test: lets SwiftUI's update and UIKit's next turn run
            }
        }
        func split() -> UISplitViewController? { pages(in: host).lazy.compactMap { $0 as? UISplitViewController }.first }
        func listPage() -> UIViewController? { pages(in: host).first { barItemCount($0) >= 2 } }
        try await settle { split() != nil && listPage()?.viewIfLoaded?.window != nil }
        let splitView = try #require(split())
        #expect(!splitView.isCollapsed)
        #expect(listPage()?.viewIfLoaded?.window != nil, "beside the workspace, the list is on screen")

        host.traitOverrides.horizontalSizeClass = .compact
        try await settle { splitView.isCollapsed }
        try await settle { listPage()?.viewIfLoaded?.window == nil }
        #expect(splitView.isCollapsed)
        #expect(listPage()?.viewIfLoaded?.window == nil, "collapsed, the open workspace is on top of the list")
    }
}
#endif
