import AppKit
import CmuxAgentBrands
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge

extension ActionRegistry {
    /// New Agent Chat's catalog rows (the + menu, right-click menus) draw the person's most used agents
    /// (``AgentTrio``, from acpmux's `newChatTrio`) in place of its symbol. Menus are built as they open, so each
    /// draws the trio `book` holds then.
    /// - Parameter book: This Mac's harness list (``HarnessIconBook``).
    func drawNewChatMark(from book: HarnessIconBook) {
        actionIconOverride = { [weak book] id, pointSize in
            guard id == .newAgentChat, let mark = book?.icons.newChatMark else { return nil }
            return mark.nsImage(size: pointSize)
        }
    }
}
