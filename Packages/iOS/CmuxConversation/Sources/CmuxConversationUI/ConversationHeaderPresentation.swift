#if canImport(UIKit)
import CmuxConversationCore
import UIKit

/// Presentation hooks for a host that uses the conversation outside Messages.
/// The package continues to own header layout, controls and transcript insets.
public struct ConversationHeaderPresentation {
    public enum ScrollEdge: Sendable, Equatable {
        /// Preserve the package's platform-specific Messages wash/blur.
        case messages
        /// Use UIKit's native soft scroll edge effect on iOS 26+, top and
        /// bottom, with nothing drawn by hand: the transcript's safe area is
        /// extended to the header's bottom (`edgeTopInset`) so the system
        /// pocket itself covers the whole floating header.
        case system
    }

    public var scrollEdge: ScrollEdge
    /// Space below the header before the transcript starts. Nil preserves
    /// Messages' portrait/landscape spacing. Negative values are clamped to zero.
    public var transcriptTopSpacing: CGFloat?
    public var actionAccessibilityLabel: String?
    public var avatarAccessibilityLabel: String?
    public var avatarAccessibilityHint: String?
    /// The leading glass circle's glyph and spoken label when it is not Back: a conversation that is
    /// the root of its screen (nothing to go back to) puts its own button there, as a tab root's
    /// leading bar button. `onBack` still runs on a tap. Nil keeps Messages' back chevron.
    public var leading: Leading?
    /// Who the header shows until the store names the conversation (``ConversationStore/info`` is
    /// nil until the backend says who is in it, and stays nil while it is unreachable): a host that
    /// knows who it talks to sets it, so the header never shows a blank avatar and no name. The
    /// store's own info replaces it. Nil leaves the header empty until then.
    public var placeholder: ConversationInfo?

    /// A leading button other than Back (``leading``).
    public struct Leading: Sendable, Equatable {
        public var symbol: String
        public var accessibilityLabel: String
        public var accessibilityIdentifier: String?

        public init(symbol: String, accessibilityLabel: String, accessibilityIdentifier: String? = nil) {
            self.symbol = symbol
            self.accessibilityLabel = accessibilityLabel
            self.accessibilityIdentifier = accessibilityIdentifier
        }
    }

    public init(
        scrollEdge: ScrollEdge = .messages,
        transcriptTopSpacing: CGFloat? = nil,
        actionAccessibilityLabel: String? = nil,
        avatarAccessibilityLabel: String? = nil,
        avatarAccessibilityHint: String? = nil,
        leading: Leading? = nil,
        placeholder: ConversationInfo? = nil
    ) {
        self.scrollEdge = scrollEdge
        self.transcriptTopSpacing = transcriptTopSpacing
        self.actionAccessibilityLabel = actionAccessibilityLabel
        self.avatarAccessibilityLabel = avatarAccessibilityLabel
        self.avatarAccessibilityHint = avatarAccessibilityHint
        self.leading = leading
        self.placeholder = placeholder
    }
}
#endif
