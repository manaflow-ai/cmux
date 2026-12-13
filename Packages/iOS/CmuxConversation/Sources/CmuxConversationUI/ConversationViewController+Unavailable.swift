#if canImport(UIKit)
import CmuxConversationCore
import UIKit

/// The host's "nothing to show" in the transcript's place (``ConversationViewController/unavailableContent``).
extension ConversationViewController {
    /// Shows, changes or removes the content-unavailable view. It never covers messages: with any
    /// in the transcript it stays away, whatever the host set.
    func updateUnavailableContent() {
        guard let configuration = unavailableContent, store.messages.isEmpty else {
            unavailableView?.removeFromSuperview()
            unavailableView = nil
            // The first-load spinner shows again while it still runs.
            initialSpinner.isHidden = !initialSpinner.isAnimating
            return
        }
        initialSpinner.isHidden = true
        if let shown = unavailableView {
            shown.configuration = configuration
            return
        }
        let shown = UIContentUnavailableView(configuration: configuration)
        shown.accessibilityIdentifier = "conversation.unavailable"
        // Over the transcript and its spinner, under the header, the composer and what they present.
        view.insertSubview(shown, belowSubview: header)
        unavailableView = shown
        layoutUnavailableContent()
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        shown.alpha = 0
        UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) { shown.alpha = 1 }
    }

    /// Between the header (and a host's pinned row) and the composer, so it stays centered in what
    /// is left when the keyboard is up.
    func layoutUnavailableContent() {
        guard let shown = unavailableView else { return }
        let top = contentTop
        let frame = CGRect(x: 0, y: top, width: view.bounds.width, height: max(0, composerContainer.frame.minY - top))
        if shown.frame != frame { shown.frame = frame }
    }
}
#endif
