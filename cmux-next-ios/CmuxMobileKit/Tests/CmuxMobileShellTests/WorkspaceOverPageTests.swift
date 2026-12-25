#if os(iOS)
import CmuxMobileAuth
import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShell

/// A link, a notification or a Feed event that shows a workspace while another workspace's page
/// is up puts the new page in the path in the same change: the path never empties on the way.
///
/// t13 L1 (2026-12-05, an ios-live pair): the shell emptied the path and pushed the new page on
/// the next turn, during the pop's transition. SwiftUI kept an empty page under UIKit's Back
/// while its path was empty, so a link from a terminal page left a black page (only Back and the
/// tab bar) that never filled in. LinkOverOpenWorkspaceUITests shows the screen.
@MainActor @Suite(.serialized, .sharedChiefScreen) struct WorkspaceOverPageTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "WorkspaceOverPageTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }))
    }

    /// The shell with `ws-cmux`'s page up on Workspaces.
    func shellOnAPage() throws -> ShellModel {
        let shell = makeShell()
        shell.tab = .workspaces
        shell.workspacesPath = [try #require(shell.store.workspace(id: "ws-cmux"))]
        return shell
    }

    /// The path once the shell's move has run and after the next turns (where the old code
    /// pushed). The move runs at once unless another suite has a shell on screen
    /// (`navigationSettled`); the old code's push came on a later turn, outside the move, so an
    /// emptied path still shows here.
    func paths(_ shell: ShellModel) async -> [[String]] {
        await shell.navigationSettled()
        let now = shell.workspacesPath.map(\.id)
        for _ in 0..<5 { await Task.yield() }
        return [now, shell.workspacesPath.map(\.id)]
    }

    @Test func aLinkOverAnotherWorkspacesPageShowsTheNewPageAtOnce() async throws {
        let shell = try shellOnAPage()
        shell.open(target: .workspace(id: "ws-web", tabID: "t-dev"))
        #expect(await paths(shell) == [["ws-web"], ["ws-web"]])
        #expect(shell.tab == .workspaces)
        #expect(shell.store.requestedTabByWorkspace["ws-web"] == "t-dev")
    }

    @Test func aLinkToAnotherTabOfThePageUpKeepsItsPage() async throws {
        let shell = try shellOnAPage()
        shell.open(target: .workspace(id: "ws-cmux", tabID: "t-zsh"))
        #expect(await paths(shell) == [["ws-cmux"], ["ws-cmux"]])
        #expect(shell.store.requestedTabByWorkspace["ws-cmux"] == "t-zsh")
    }

    @Test func openInNewWorkspaceOverAPageShowsItAtOnce() async throws {
        let shell = try shellOnAPage()
        shell.show(workspace: try #require(shell.store.workspace(id: "ws-ios")))
        #expect(await paths(shell) == [["ws-ios"], ["ws-ios"]])
    }

    /// The screen, not only the model: the real shell hosted in a window, a page up, then a link to
    /// another workspace while SwiftUI applies each change of the path before anything queued
    /// after it runs (a busy main thread: a live Mac publishing, a terminal streaming). The old
    /// two-step open started the pop, pushed during it, and the stack ended with a page over the
    /// list while the shell's path was empty: the blank page of t13 L1.
    ///
    /// Every wait is for a state, with a generous deadline: every kit suite shares this process's
    /// main thread, and under CI load the shell took longer than the fixed 1 s and 3 s it was given
    /// to build its tabs and push the page (2026-12-15: no navigation stack yet). The blank page
    /// stays, so waiting for the right screen still fails on it.
    @Test func theStackShowsTheLinkedPageWhenSwiftUIAppliesEachChangeAtOnce() throws {
        let store = AppStore.mock()
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let suite = "WorkspaceOverPageTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let kept = KeptModel<ShellModel>()
        let host = UIHostingController(rootView: ShellView(
            store: store, auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(), live: nil,
            options: ShellLaunchOptions(arguments: ["-cmux-mobile-no-restore"]), kept: kept))
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func apply() {
            host.view.setNeedsLayout()
            window.layoutIfNeeded()
            CATransaction.flush()
        }
        func drain(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        drain(30) { kept.current != nil }
        let shell = try #require(kept.current)
        shell.tab = .workspaces
        shell.workspacesPath = [try #require(store.workspace(id: "ws-cmux"))]
        apply()
        drain(30) {
            guard let stack = Self.workspacesStack(window) else { return false }
            return stack.viewControllers.count == 2 && stack.transitionCoordinator == nil
        }
        let stack = try #require(Self.workspacesStack(window), "no navigation stack on Workspaces")
        #expect(stack.viewControllers.count == 2, "ws-cmux's page never came up")

        shell.open(target: .workspace(id: "ws-web", tabID: "t-dev"))
        apply()
        drain(3)
        apply()
        // Then the screen at rest for the shell's path: the page the link opened, no transition running.
        drain(30) {
            stack.transitionCoordinator == nil && shell.workspacesPath.map(\.id) == ["ws-web"] && stack.viewControllers.count == 2
        }
        let ids = shell.workspacesPath.map(\.id)
        let pages = stack.viewControllers.count - 1
        print("CMUX_LINK_OVER_PAGE hosted: path=\(ids) pages=\(pages) tabBarHidden=\(stack.tabBarController?.isTabBarHidden ?? false)")
        Self.attachScreen(window, named: "link-over-page-hosted.png")
        #expect(ids == ["ws-web"], "the shell's path after the link: \(ids)")
        #expect(pages == ids.count, "UIKit shows \(pages) page(s) over the list for the shell's path \(ids): a blank page")
    }

    /// The navigation stack of the Workspaces tab (the selected tab).
    static func workspacesStack(_ window: UIWindow) -> UINavigationController? {
        func tabs(_ controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            return controller.children.lazy.compactMap(tabs).first
        }
        func stack(_ controller: UIViewController) -> UINavigationController? {
            if let navigation = controller as? UINavigationController { return navigation }
            return controller.children.lazy.compactMap(stack).first
        }
        guard let root = window.rootViewController, let selected = tabs(root)?.selectedViewController else { return nil }
        return stack(selected)
    }

    static func attachScreen(_ window: UIWindow, named name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
            if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) { window.layer.render(in: context.cgContext) }
        }
        if let png = image.pngData() { Attachment.record(png, named: name) }
    }

    @Test func aFeedTerminalEventOverItsOwnPageKeepsThePage() async throws {
        let shell = try shellOnAPage()
        let item = FeedItem(id: "f1", kind: .finished, workspaceID: "ws-cmux", tabID: "t-zsh", agentName: "Claude", harness: "claude",
                            workspaceTitle: "cmux", markdown: "done", quote: nil, createdAt: Date())
        shell.openTerminal(item)
        #expect(await paths(shell) == [["ws-cmux"], ["ws-cmux"]])
        #expect(shell.store.requestedTabByWorkspace["ws-cmux"] == "t-zsh")
    }
}
#endif
