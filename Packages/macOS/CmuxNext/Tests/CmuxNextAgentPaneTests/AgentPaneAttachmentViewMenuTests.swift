import AppKit
import Testing
@testable import CmuxNextAgentPane

/// Attachment layout (`agentPane.attachmentView`) lives in Settings > Chats, not in the sent-prompt
/// native right-click menu.
@Suite
@MainActor
struct AgentPaneAttachmentViewMenuTests {
    static func menu(report: [String: Any], page: @escaping (String, [String: String]) -> Void = { _, _ in }) -> NSMenu {
        let menu = NSMenu()
        AgentPaneContextMenu.rebuild(menu, target: AgentPaneMessageTarget(report: report), devTools: false,
                                     actions: .init(copy: { _ in }, fork: { _ in }, page: page))
        return menu
    }

    @Test func sentPromptRightClickOmitsAttachmentViewRows() {
        for report: [String: Any] in [
            ["text": "look", "attachmentView": "inline"],
            ["text": "look", "attachmentView": "strip"],
            ["text": "look"],
            ["text": "look", "attachmentView": "both"],
        ] {
            let titles = Self.menu(report: report).items.map(\.title)
            #expect(!titles.contains(AgentPaneMenuStrings.attachmentsInline))
            #expect(!titles.contains(AgentPaneMenuStrings.attachmentsAtTop))
        }
    }
}
