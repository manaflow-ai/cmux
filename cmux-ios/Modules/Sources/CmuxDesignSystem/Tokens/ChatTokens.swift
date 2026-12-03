import SwiftUI

// Tokens of the Chief conversation's own chrome (the streaming reply, the bar under the header,
// Chief's info page). The transcript itself is drawn by CmuxConversation, which follows Messages
// with UIKit's system colors; these are the same system values (with their Increase Contrast
// variants), so what the app draws around the transcript matches it in both appearances.

extension Palette {
    /// Chief's bubble while a reply streams, and the typing dots' capsule (system gray 5).
    public static let chatIncomingBubble = ColorToken(
        dark: RGBA(0x2C2C2E), light: RGBA(0xE5E5EA),
        darkHighContrast: RGBA(0x363638), lightHighContrast: RGBA(0xD8D8DC)
    )
    /// The info page's round quick actions (tertiary system fill).
    public static let chatQuickActionFill = ColorToken(
        dark: RGBA(0x767680, alpha: 0.24), light: RGBA(0x767680, alpha: 0.12),
        darkHighContrast: RGBA(0x767680, alpha: 0.32), lightHighContrast: RGBA(0x767680, alpha: 0.2)
    )
    /// The mark of a failed turn (system orange).
    public static let chatFailureMark = ColorToken(
        dark: RGBA(0xFF9F0A), light: RGBA(0xFF9500),
        darkHighContrast: RGBA(0xFFB340), lightHighContrast: RGBA(0xC93400)
    )
}

extension Typeface {
    /// The status line under a streaming reply, and a step's text.
    public static let chatStatus = Font.caption
    /// A step's title in the run's details.
    public static let chatStepTitle = Font.caption.weight(.semibold)
    /// The chevron that opens the run's details.
    public static let chatDisclosure = Font.caption2.weight(.semibold)
}
