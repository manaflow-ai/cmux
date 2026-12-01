import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
import CmuxNextAccount
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// Leo, 2026-11-25: "and then the rendering of stuff changes? the pane itself switches over when you're in
/// cloud". A Cloud start in place from this Mac's chat keeps that chat's page: the same view (its React tree,
/// composer, transcript and scroll) carries the Cloud chat from Enter to the end. Before, `CloudStartChat.front`
/// released the Mac tab's page and the tab drew the Cloud tab's own, second page: a remount, which this fails on.
@MainActor @Suite(.serialized)
struct CloudStartKeepsOnePageTests {
    private actor CloudHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    private let mac = AgentTabKey(machine: "local", key: "mac-tab")
    private let cloud = AgentTabKey(machine: "vm-1", key: "cloud-tab")

    private func page(in directory: URL) throws -> AgentPaneView {
        let file = directory.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        return try #require(AgentPaneView(model: AgentPaneModel(host: CloudHost(), allowsTabConversion: true), source: .engine(file.deletingLastPathComponent())))
    }

    @Test func theKillSwitchSwapsPagesAsBefore() {
        #expect(!CloudStartCore().keepsPage(inPlace: true, pageLive: true, cloudPageFree: true, onePaneEnv: "0"))
        #expect(!CloudStartCore().keepsPage(inPlace: true, pageLive: true, cloudPageFree: false, onePaneEnv: nil))
    }

}
