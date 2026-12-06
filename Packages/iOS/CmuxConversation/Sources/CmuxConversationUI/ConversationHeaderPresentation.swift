#if canImport(UIKit)
import UIKit

/// Presentation hooks for a host that uses the conversation outside Messages.
/// The package continues to own header layout, controls and transcript insets.
///
/// The transcript's top and bottom scroll edges are always UIKit's own (iOS 26+): the header and
/// the composer are `UIScrollEdgeElementContainerInteraction` containers, and the transcript's
/// safe area reaches the header's bottom (`edgeTopInset`), so the system effect covers the whole
/// floating header. Nothing draws an edge by hand (scripts/cmux-next/check-native-scroll-edges.py).
public struct ConversationHeaderPresentation {
    /// Space below the header before the transcript starts. Nil preserves
    /// Messages' portrait/landscape spacing. Negative values are clamped to zero.
    public var transcriptTopSpacing: CGFloat?
    public var actionAccessibilityLabel: String?
    public var avatarAccessibilityLabel: String?
    public var avatarAccessibilityHint: String?

    public init(
        transcriptTopSpacing: CGFloat? = nil,
        actionAccessibilityLabel: String? = nil,
        avatarAccessibilityLabel: String? = nil,
        avatarAccessibilityHint: String? = nil
    ) {
        self.transcriptTopSpacing = transcriptTopSpacing
        self.actionAccessibilityLabel = actionAccessibilityLabel
        self.avatarAccessibilityLabel = avatarAccessibilityLabel
        self.avatarAccessibilityHint = avatarAccessibilityHint
    }
}
#endif
