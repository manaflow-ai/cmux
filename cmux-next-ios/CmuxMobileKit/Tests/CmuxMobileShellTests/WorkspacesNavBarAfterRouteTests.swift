import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing

#if os(iOS)
import UIKit
@testable import CmuxMobileDesign
@testable import CmuxMobileShell

/// Aziz, 2026-12-04: the app opened a workspace on its own (a relaunch's restore), and after Back the
/// Workspaces list had no navigation bar at all. The workspace page hides the bar; the list's root,
/// which never showed before the push, never asked for it back.
///
/// The bar is now each page's own (`navigationBarOwned`): the page on top of its stack puts its
/// state on the navigation controller, whatever path put it there. And code that moves the shell
/// (`navigate`) selects the tab first and changes its stack after, one step at a time
/// (`WorkspacesNavBarAfterRouteUITests` drives both in the app; these check the contracts).
@MainActor @Suite(.serialized) struct WorkspacesNavBarAfterRouteTests {
    typealias Owner = NavigationBarEnforcer.Controller

    /// A stack with its root and a pushed page, each holding its bar owner, as Workspaces with a
    /// workspace open; `restored`: built with the page already on it (the launch restore).
    func stack(restored: Bool) -> (UINavigationController, root: Owner, page: Owner) {
        let root = UIViewController(), page = UIViewController()
        let navigation = UINavigationController()
        if restored {
            navigation.setViewControllers([root, page], animated: false)
        } else {
            navigation.setViewControllers([root], animated: false)
            navigation.pushViewController(page, animated: false)
        }
        return (navigation, mount(Owner(hidden: false), in: root), mount(Owner(hidden: true), in: page))
    }

    func mount(_ owner: Owner, in host: UIViewController) -> Owner {
        host.addChild(owner)
        host.view.addSubview(owner.view)
        owner.didMove(toParent: host)
        return owner
    }

    func nextTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test(arguments: [false, true])
    func theRootTakesItsBarBackAfterThePageThatHidIt(restored: Bool) {
        let (navigation, root, page) = stack(restored: restored)
        page.apply(animated: false)
        #expect(navigation.isNavigationBarHidden, "the workspace page hides the bar")
        // Under the page, the root says nothing.
        root.apply(animated: false)
        #expect(navigation.isNavigationBarHidden)
        navigation.popViewController(animated: false)
        // On top again (its appear, its window, an update): its bar is back.
        root.apply(animated: false)
        #expect(!navigation.isNavigationBarHidden, "Back leaves the root with its bar")
        // The page that left says nothing about the root's bar.
        page.apply(animated: false)
        #expect(!navigation.isNavigationBarHidden)
    }

    /// A push or pop that ends settles the bar of whichever page is on top: the root after Back,
    /// with no appear callback of its own, and the page again after a cancelled back swipe, whose
    /// start showed the root's bar alongside the finger.
    @Test(arguments: [false, true])
    func theEndOfAPushOrPopSettlesTheTopPagesBar(restored: Bool) {
        let (navigation, root, page) = stack(restored: restored)
        page.apply(animated: false)
        root.apply(animated: false)
        // A cancelled back swipe: the root's bar came in with the finger, the page stays on top.
        navigation.setNavigationBarHidden(false, animated: false)
        NavigationTransitions.shared.settle(navigation)
        #expect(navigation.isNavigationBarHidden, "the page keeps its hidden bar after a cancelled swipe")
        // A finished one: the root is on top and says nothing more itself.
        navigation.popViewController(animated: false)
        NavigationTransitions.shared.settle(navigation)
        #expect(!navigation.isNavigationBarHidden, "Back leaves the root with its bar")
    }

    @Test func anUpdateSetsTheBarAfterTheUpdateNotDuringIt() async {
        let (navigation, root, _) = stack(restored: true)
        navigation.popViewController(animated: false)
        navigation.setNavigationBarHidden(true, animated: false)
        root.applyAfterUpdate()
        #expect(navigation.isNavigationBarHidden)
        await nextTurn()
        #expect(!navigation.isNavigationBarHidden)
    }

    // MARK: Moves the app makes on its own

    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "WorkspacesNavBarAfterRouteTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }), feedEnabled: false)
    }

    /// Every entry point that opens a workspace in code ends on Workspaces with only that page.
    @Test func everyRouteToAWorkspaceEndsOnItsPageAlone() throws {
        let cmux = try #require(makeShell().store.workspace(id: "ws-cmux"))
        let opens: [(String, (ShellModel) -> Void)] = [
            ("a link or notification", { $0.open(target: .workspace(id: "ws-cmux", tabID: nil)) }),
            ("Open in New Workspace", { $0.show(workspace: cmux) }),
            ("New Task", { $0.startedTask([cmux]) }),
        ]
        for (name, open) in opens {
            for before in [[], ["ws-web"], ["ws-cmux"]] {
                let shell = makeShell()
                shell.tab = .workspaces
                shell.workspacesPath = before.compactMap { shell.store.workspace(id: $0) }
                shell.tab = .chief
                open(shell)
                #expect(shell.tab == .workspaces, "\(name) from \(before)")
                #expect(shell.workspacesPath.map(\.id) == ["ws-cmux"], "\(name) from \(before)")
            }
        }
    }

    /// The launch restore opens through the same move.
    @Test func theLaunchRestoreOpensTheSavedWorkspace() {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "WorkspacesNavBarAfterRouteTests-\(UUID().uuidString)")!
        let saved = LastOpenLocation(rootTab: LastOpenLocation.workspacesTab, workspaceID: "ws-cmux", macID: "mac-studio")
        let shell = ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                               lastOpen: LastOpenMemory(load: { saved }, save: { _ in }), feedEnabled: false)
        shell.beginRestore()
        #expect(shell.tab == .workspaces)
        #expect(shell.workspacesPath.map(\.id) == ["ws-cmux"])
    }

    /// A step for a stack whose tab the person left meanwhile is dropped, never pushed out of sight.
    @Test func aPathStepForATabNotShownIsDropped() throws {
        let shell = makeShell()
        let cmux = try #require(shell.store.workspace(id: "ws-cmux"))
        shell.tab = .settings
        shell.navigate([.workspaces([cmux], rebuild: true)])
        #expect(shell.workspacesPath.isEmpty)
        #expect(shell.tab == .settings)
    }
}
#endif
