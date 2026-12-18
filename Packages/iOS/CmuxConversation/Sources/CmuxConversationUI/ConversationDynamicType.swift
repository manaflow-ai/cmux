#if canImport(UIKit)
import UIKit

/// Text sizes follow Dynamic Type at every category, including the
/// accessibility sizes: fonts are re-read from `ConversationTheme` whenever a
/// row is configured, and a category change rebuilds every cached layout.
extension MessageCell {
    func applyScaledFonts() {
        let t = ConversationTheme.self
        senderLabelIfLoaded?.font = t.senderNameFont
        quoteIfLoaded?.label.font = t.quoteFont
        footerLabel.font = t.footerFont
        editedLabelIfLoaded?.font = t.editedFont
        // "N Replies" is semibold like "Delivered" (simulator Messages 27.0).
        repliesLabelIfLoaded?.font = t.footerFont
        quoteIfLoaded?.replies.font = t.quoteRepliesFont
        timeLabelIfLoaded?.font = t.timestampDrawerFont
    }
}

extension UITraitCollection {
    /// Whether a change from `previous` alters text metrics (size or Bold Text).
    func changesTextMetrics(from previous: UITraitCollection?) -> Bool {
        guard let previous else { return false }
        return previous.preferredContentSizeCategory != preferredContentSizeCategory
            || previous.legibilityWeight != legibilityWeight
    }
}
#endif
