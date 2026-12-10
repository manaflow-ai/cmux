#if os(iOS)
import UIKit

/// The new-chat prompt ("What should Claude do?") sits centered between the header and the
/// composer. With the keyboard up on a small phone, or at the largest text sizes, that space can be
/// shorter than the prompt, and the prompt drew under the composer and its edit menu (I17,
/// Aziz's screenshot of 2026-12-03). It shows only when it fits whole in that space, with
/// ``margin`` to spare at each edge; otherwise the composer has the screen to itself.
enum ChatEmptyStateFit {
    /// Space kept clear above and below the prompt, in points.
    static let margin: CGFloat = 8

    /// Whether a prompt `content` tall fits in an open area `open` tall.
    static func fits(content: CGFloat, open: CGFloat) -> Bool {
        content > 0 && content + 2 * margin <= open
    }
}

extension ChatTranscriptController {
    /// Shows the empty state only when it fits the open area (``ChatEmptyStateFit``). Its alpha, not
    /// its constraints, so the layout pass never changes what it measures.
    func fitEmptyState() {
        let content = emptyHost.view.intrinsicContentSize.height
        let fits = ChatEmptyStateFit.fits(content: content, open: openArea.layoutFrame.height)
        let alpha: CGFloat = fits ? 1 : 0
        if emptyHost.view.alpha != alpha { emptyHost.view.alpha = alpha }
        // Hidden from VoiceOver too while it does not show.
        if emptyHost.view.accessibilityElementsHidden == fits { emptyHost.view.accessibilityElementsHidden = !fits }
    }
}
#endif
