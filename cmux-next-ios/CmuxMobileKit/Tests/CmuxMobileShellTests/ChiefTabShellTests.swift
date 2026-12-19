#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileChief
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// The first tab is Chief, and its root is the main Chief's conversation (Aziz, 2026-12-06).
@MainActor @Suite(.serialized, .sharedChiefScreen) struct ChiefTabShellTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "ChiefTabShellTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }))
    }

    @Test func theFirstTabIsChief() {
        #expect(RootTab.shown(feedEnabled: false).first == .chief)
        #expect(RootTab.shown(feedEnabled: true).first == .chief)
        #expect(makeShell().tab == .chief)
    }

    /// `-cmux-mobile-tab home`, the tab's name before, still opens it (older scripts and scenes).
    @Test func theOldLaunchNameStillOpensChief() {
        #expect(RootTab(launchName: "home") == .chief)
        #expect(RootTab(launchName: "chief") == .chief)
        #expect(RootTab(launchName: "workspaces") == .workspaces)
        #expect(RootTab(launchName: "nope") == nil)
    }

    /// Opening the main Chief from the tab (New Message, a link) comes back to the root; it never
    /// pushes a second copy of the conversation over it.
    @Test func openingTheMainChiefComesBackToTheRoot() {
        let shell = makeShell()
        shell.tab = .chief
        shell.openInChief(.chief(ChiefSources.shared.primaryPlace))
        #expect(shell.chiefPath.isEmpty)
        // Another conversation goes over it; the main Chief brings the root back.
        shell.openInChief(.agent(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude")))
        #expect(shell.chiefPath.count == 1)
        shell.openInChief(.chief(ChiefSources.shared.primaryPlace))
        #expect(shell.chiefPath.isEmpty)
    }

    /// Composing to the main Chief: the root with its message box focused, nothing pushed.
    @Test func composingToTheMainChiefFocusesTheRootsMessageBox() {
        let shell = makeShell()
        shell.tab = .chief
        _ = ChiefSources.shared.primary.takeCarriedComposer()
        shell.openInChief(.chiefComposing(ChiefSources.shared.primaryPlace))
        #expect(shell.chiefPath.isEmpty)
        #expect(ChiefSources.shared.primary.takeCarriedComposer()?.focused == true)
    }

    /// Aziz, 2026-12-07: "swiping teams sidebar doesnt work when chief tab is focused". The drawer opens
    /// by drag at every tab root, Chief's conversation included (it shares the swipe with the reply
    /// swipe, TeamDrawerSwipe); a conversation pushed over Chief keeps its back swipe instead.
    @Test func theDrawerOpensByDragAtEveryTabRootChiefIncluded() {
        let shell = makeShell()
        shell.tab = .workspaces
        #expect(shell.sidebar.allowsInteractiveOpen)
        shell.tab = .chief
        #expect(shell.sidebar.allowsInteractiveOpen)
        shell.openInChief(.agent(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude")))
        #expect(shell.chiefPath.count == 1)
        #expect(!shell.sidebar.allowsInteractiveOpen)
        shell.chiefPath = NavigationPath()
        #expect(shell.sidebar.allowsInteractiveOpen)
    }
}
#endif
