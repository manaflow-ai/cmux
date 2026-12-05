import CmuxMobileAuth
import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

#if os(iOS)
/// A link, a notification or a Feed event that shows a workspace while another workspace's page
/// is up puts the new page in the path in the same change: the path never empties on the way.
///
/// t13 L1 (2026-12-05, an ios-live pair): the shell emptied the path and pushed the new page on
/// the next turn, during the pop's transition. SwiftUI kept an empty page under UIKit's Back
/// while its path was empty, so a link from a terminal page left a black page (only Back and the
/// tab bar) that never filled in. LinkOverOpenWorkspaceUITests shows the screen.
@MainActor @Suite struct WorkspaceOverPageTests {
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

    /// The path now and after the next turns (where the old code pushed).
    func paths(_ shell: ShellModel) async -> [[String]] {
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
