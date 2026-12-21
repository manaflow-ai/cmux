#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-18: menus make him "chase" their options. Agent Chats' Filter menu (Chats or
/// Archived, Stop All Agents) was declared in the screen's body, which read the chats to know
/// whether any worked; the Mac rewrites a working chat several times a second, and SwiftUI
/// re-hosts a bar's items on each run of the view that declares them, so the menu was built again
/// while it was open. It is built from a snapshot of what it shows now (`AgentChatsFilterBar`).
@MainActor
@Suite(.serialized) struct AgentChatsFilterMenuStillTests {
    private func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @Test func agentsAtWorkDoNotRebuildTheFilterMenu() async throws {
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
        defer { window.isHidden = true }
        settle(1.0)
        let built = MenuBuildProbe.count("agentChats.filter")
        #expect(built > 0, "the Filter menu was never built")
        #expect(!model.activeChats.isEmpty)

        // Twenty live updates of the working chat (its time moves; it keeps working).
        for n in 1 ... 20 {
            backend.tell(AgentChatsLiveListTests.live("c0", status: "running", updated: 2000 + Double(n)))
            model.liveChanged()
            settle(0.05)
        }
        settle()
        #expect(model.chats.first { $0.id == "c0" }?.updatedAt == Date(timeIntervalSince1970: 2020), "the live updates never landed")
        #expect(MenuBuildProbe.count("agentChats.filter") == built,
                "the Filter menu was built \(MenuBuildProbe.count("agentChats.filter") - built) more times over 20 live updates of a working chat")
    }
}
#endif
