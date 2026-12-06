import AppKit
import CmuxNextDesign

/// A tab hover card's one button (CMUX-2256, `TabHoverAction`): Reload for a page not responding, Sleep for a heavy
/// page in the background. The card can be entered only while it shows (`TabHoverCardController.hasAction`).
final class TabHoverCardActionButton: NSButton {
    /// Runs the shown action on the tab (the controller sends `TabStripIntent.runTabAction`).
    var onAction: ((TabHoverAction) -> Void)?
    private(set) var shown: TabHoverAction?

    convenience init() {
        self.init(frame: .zero)
        (bezelStyle, controlSize, font) = (.push, .small, HoverCardStyle.shared.secondaryFont)
        (target, action, isHidden) = (self, #selector(run), true)
    }

    /// Shows `next`'s title, or hides the button for nil.
    func show(_ next: TabHoverAction?) {
        shown = next
        (title, isHidden) = (next?.title ?? "", next == nil)
    }

    @objc private func run() {
        if let shown { onAction?(shown) }
    }
}
