import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextLayout
import Testing

/// Lawrence, 2026-12-06: "if i drag a file or image in to a chat gui input area, it must immediately
/// focus the chat input gui area ... even if that pane wasn't focused, we should focus it". A file
/// dropped on an agent chat in a pane that is not the focused one makes that pane the focused one
/// (and its window key), so the keys reach the message box the page focuses (composer/dropFocus.ts).
extension FocusUnreadPaneFlashTests {
    @Test func aFileDroppedOnAChatInAnUnfocusedPaneFocusesThatPane() async throws {
        let fixture = try await Self.open(agentChat: true)
        defer {
            fixture.controller.teardown()
            fixture.window.close()
        }
        #expect(fixture.controller.focus.state.pane == fixture.quiet.id, "the fixture starts in the other pane")
        let pane = try #require(fixture.content.panes[LayoutPaneID(fixture.unread.id)], "the chat's pane has no controller")
        try await PinnedPageTests.until({ pane.currentContent.flatMap { if case .agent = $0 { true } else { nil } } == true },
                                        report: { "the chat's pane never showed its chat" })
        guard case .agent(let chat)? = pane.currentContent else { Issue.record("no chat view"); return }
        let drop = try #require(chat.onDropFocus, "the chat's pane wired no drop focus")

        drop()

        try await PinnedPageTests.until({ fixture.controller.focus.state.pane == fixture.unread.id },
                                        report: { "the drop left the focus in \(String(describing: fixture.controller.focus.state.pane))" })
    }
}
