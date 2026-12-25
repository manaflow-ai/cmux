#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-18: menus make him "chase" their options. Each Agent Chats row's hold menu (Open
/// in This Workspace, Open in New Workspace, Archive) was declared in the list's body, which reads
/// every row; the Mac rewrites a working chat several times a second (its status, its age), so
/// every row's menu was built again with each live update, the open one too.
@MainActor
@Suite(.serialized) struct AgentChatsRowMenuStillTests {
    private func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func screen() async -> (AgentChatsLiveListTests.LiveBackend, AgentChatsModel, UIWindow) {
        let backend = AgentChatsLiveListTests.LiveBackend()
        backend.pages[nil] = AgentChatPage(chats: [AgentChatsLiveListTests.chat("c0", status: "running"),
                                                   AgentChatsLiveListTests.chat("c1"), AgentChatsLiveListTests.chat("c2")],
                                           nextCursor: nil)
        let model = AgentChatsModel(macID: "mac-1", backend: backend, memory: nil)
        await model.load()
        let source = WorkspaceTabsSource(store: AppStore.mock(), workspaceID: "ws-web")
        let controller = UIHostingController(rootView: NavigationStack { AgentChatsScreen(source: source, model: model) })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        settle(1.0)
        return (backend, model, window)
    }

    @Test func agentsAtWorkDoNotRebuildTheRowsMenus() async throws {
        let (backend, model, window) = await screen()
        defer { window.isHidden = true }
        let built = MenuBuildProbe.count("agentChats.row")
        try #require(built > 0, "no row's menu was ever built")

        // Twenty live updates of the working chat (its time moves; it keeps working).
        for n in 1 ... 20 {
            backend.tell(AgentChatsLiveListTests.live("c0", status: "running", updated: 2000 + Double(n)))
            model.liveChanged()
            settle(0.05)
        }
        settle()
        #expect(model.chats.first { $0.id == "c0" }?.updatedAt == Date(timeIntervalSince1970: 2020), "the live updates never landed")
        #expect(MenuBuildProbe.count("agentChats.row") == built,
                "the rows' menus were built \(MenuBuildProbe.count("agentChats.row") - built) more times over 20 live updates of a working chat; per row \(["c0", "c1", "c2"].map { MenuBuildProbe.count("agentChats.row.\($0)") })")
    }
}
#endif
