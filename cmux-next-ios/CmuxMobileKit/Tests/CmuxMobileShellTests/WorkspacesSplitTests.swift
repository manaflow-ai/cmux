import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell
@testable import CmuxMobileWorkspaces

#if os(iOS)
import UIKit

/// The Workspaces tab in the `wide` layout (iPad or iPhone Duo's inner display): the list stays beside the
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

    /// After a fold the stack keeps the open workspace until UIKit shows it. iPhone Duo's fold hands
    /// the stack the open workspace, and SwiftUI sometimes wrote an empty path before ever pushing
    /// the page (4 of 32 dumped folds). That write is refused and the stack is handed the path
    /// again. Once the page is on screen, going back closes it as before.
    @Test func afterAFoldTheStackKeepsThePageUntilItShows() throws {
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

    /// Without a fold (every iPhone) the stack's writes always go through: back to the page
    /// under, and back to the list, with no page ever reported on screen.
    @Test func withoutAFoldTheStackIsNeverHeld() throws {
        let shell = makeShell()
        let two = Array(shell.store.workspaces.prefix(2))
        try #require(two.count == 2)
        shell.tab = .workspaces
        shell.workspacesPath = two
        shell.workspacesStackWrote([two[0]])
        #expect(shell.workspacesPath == [two[0]])
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath.isEmpty)
    }

    /// A fold holds the stack for a bounded time only: past it, a write goes through even if the
    /// page never showed, so a person's back is never blocked for longer.
    @Test func aFoldHoldsTheStackForABoundedTime() throws {
        let shell = makeShell()
        shell.workspacesStackSettleTime = .zero
        shell.workspacesSplit = true
        try openWorkspace(shell)
        shell.workspacesSplit = false
        shell.workspacesStackWrote([])
        #expect(shell.workspacesPath.isEmpty)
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
            // Up to 30 s; done returns at once.
            for _ in 0..<3000 where !done() {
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

    @MainActor private final class VoiceCount {
        var started = 0, stopped = 0
    }

    /// Live Build stays up through a fold and back, with one voice session: the container under it
    /// is swapped and the workspace's page is built again, and neither ends it.
    @Test func foldingAndUnfoldingKeepLiveBuild() async throws {
        let shell = makeShell()
        try openWorkspace(shell)
        let voice = VoiceCount()
        shell.liveBuild = LiveBuildHost(voice: LiveBuildVoice(start: { _ in voice.started += 1 }, stop: { voice.stopped += 1 },
                                                              pane: { _, _, _ in AnyView(Text(verbatim: "voice")) }))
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
        func presented() -> UIViewController? {
            var queue: [UIViewController] = [host]
            while let next = queue.popLast() {
                if let up = next.presentedViewController { return up }
                queue.append(contentsOf: next.children)
            }
            return nil
        }
        func settle(until done: () -> Bool) async throws {
            // Up to 30 s; done returns at once.
            for _ in 0..<3000 where !done() {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10)) // test: lets SwiftUI's update and the cover's presentation run
            }
        }
        try await settle { shell.workspacesSplit && !enforcers(in: host).isEmpty }
        let workspace = try #require(shell.workspacesPath.last)
        let chat = try #require(workspace.tabs.first { $0.kind == .agent })
        shell.liveBuild.open(WorkspaceTabsSource(store: shell.store, workspaceID: workspace.id), tabID: chat.id)
        try await settle { presented() != nil }
        let cover = try #require(presented()), model = try #require(shell.liveBuild.model)
        for wide in [false, true] {
            layout(wide)
            try await settle { shell.workspacesSplit == wide }
            try await Task.sleep(for: .milliseconds(700)) // test: a dismissal would run in this time
            #expect(presented() === cover, "wide \(wide): the same screen stays up")
            #expect(shell.liveBuild.model === model)
            #expect(voice.started == 1 && voice.stopped == 0, "wide \(wide): one voice session")
        }
        shell.liveBuild.close()
        try await settle { presented() == nil }
        #expect(presented() == nil, "closed, the screen goes")
        try await settle { !shell.liveBuild.coversPages }
        #expect(!shell.liveBuild.coversPages, "the workspace has its pages back")
        #expect(voice.stopped == 1)
        // Opened again, folded, and closed on the cover display.
        shell.liveBuild.open(WorkspaceTabsSource(store: shell.store, workspaceID: workspace.id), tabID: chat.id)
        try await settle { presented() != nil }
        #expect(presented() != nil, "it opens again")
        layout(false)
        try await settle { !shell.workspacesSplit }
        shell.liveBuild.close()
        try await settle { presented() == nil && !shell.liveBuild.coversPages }
        #expect(presented() == nil && !shell.liveBuild.coversPages, "folded, Close closes it")
        #expect(voice.started == 2 && voice.stopped == 2)
    }
}
#endif
