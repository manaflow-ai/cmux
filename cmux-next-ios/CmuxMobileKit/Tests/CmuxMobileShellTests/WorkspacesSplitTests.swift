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

    /// A fold builds the stack with the open workspace already pushed, and the list under it
    /// declares no bar buttons until it shows again: declared there, the cover display's floating
    /// bar could keep them, empty, over the workspace. Another workspace opened from the page keeps
    /// the hold; going back to the list ends it.
    @Test func aWorkspaceKeptOpenAcrossAFoldHoldsTheListsBarItemsUntilTheListShows() throws {
        let shell = makeShell()
        shell.workspacesSplit = true
        try openWorkspace(shell)
        #expect(shell.workspacesListBarItemsHeld)
        shell.workspacesSplit = false
        #expect(shell.workspacesListBarItemsHeld, "folded: the workspace covers the list")
        shell.workspacesPath = [try #require(shell.store.workspaces.last)]
        #expect(shell.workspacesListBarItemsHeld, "another workspace from the page still covers it")
        shell.workspacesPath = []
        #expect(!shell.workspacesListBarItemsHeld, "back on the list, its buttons are back")
    }

    /// A workspace pushed over the list, as on every iPhone, never holds the list's bar buttons:
    /// the push and the pop keep their bar as before.
    @Test func aWorkspacePushedOverTheListNeverHoldsItsBarItems() throws {
        let shell = makeShell()
        try openWorkspace(shell)
        #expect(!shell.workspacesListBarItemsHeld)
        shell.workspacesPath = []
        try openWorkspace(shell)
        #expect(!shell.workspacesListBarItemsHeld)
    }

    /// Unfolding with a pushed workspace puts it beside the list, so the next fold builds the stack
    /// with it pushed again: the hold starts with the unfold.
    @Test func unfoldingWithAPushedWorkspaceHoldsTheBarItemsForTheNextFold() throws {
        let shell = makeShell()
        try openWorkspace(shell)
        #expect(!shell.workspacesListBarItemsHeld)
        shell.workspacesSplit = true
        #expect(shell.workspacesListBarItemsHeld)
        shell.workspacesSplit = false
        #expect(shell.workspacesListBarItemsHeld)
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

    /// The Workspaces stack in `controller`'s tree: the navigation controller with `count` pages.
    func workspacesStack(in controller: UIViewController, count: Int) -> UINavigationController? {
        var queue = [controller]
        while let next = queue.popLast() {
            if let nav = next as? UINavigationController, nav.viewControllers.count == count { return nav }
            queue.append(contentsOf: next.children)
        }
        return nil
    }

    /// The bar buttons a page declares, wherever UIKit keeps them.
    func barItems(of page: UIViewController) -> Int {
        let item = page.navigationItem
        let groups = item.leadingItemGroups + item.centerItemGroups + item.trailingItemGroups
        return (item.leftBarButtonItems ?? []).count + (item.rightBarButtonItems ?? []).count
            + groups.reduce(0) { $0 + $1.barButtonItems.count }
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
        let folded = try #require(workspacesStack(in: host, count: 2), "folded, the stack has the list and the workspace")
        #expect(barItems(of: folded.viewControllers[0]) == 0, "the list under the workspace declares no bar buttons")

        layout(true)
        try await settle { !tabs.isTabBarHidden }
        #expect(!tabs.isTabBarHidden, "unfolded, the workspace is beside the list and the bar is back")
        #expect(shell.workspacesPath.count == 1, "the workspace stays open unfolded")
    }

    /// Folded with a workspace open, then back to the list: the list's bar buttons come back.
    @Test func backOnTheListAfterAFoldItsBarButtonsReturn() async throws {
        let shell = makeShell()
        try openWorkspace(shell)
        let host = UIHostingController(rootView: ShellTabs(shell: shell))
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
        try await settle { shell.workspacesSplit }
        host.traitOverrides.horizontalSizeClass = .compact
        try await settle { workspacesStack(in: host, count: 2) != nil }
        let stack = try #require(workspacesStack(in: host, count: 2))
        #expect(barItems(of: stack.viewControllers[0]) == 0)

        shell.workspacesPath = []
        try await settle { stack.viewControllers.count == 1 && barItems(of: stack.viewControllers[0]) > 0 }
        #expect(stack.viewControllers.count == 1)
        #expect(barItems(of: stack.viewControllers[0]) >= 2, "Teams, and the filter and New Workspace group")
    }
}
#endif
