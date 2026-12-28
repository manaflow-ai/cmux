public import AppKit
public import CmuxNextDesignTokens

extension CmuxToastTone {
    /// The tone's color in the theme in effect: the accent for news, else the theme's status colors.
    @MainActor public var color: NSColor {
        switch self {
        case .neutral, .working: Palette.accentFill
        case .success: Palette.success
        case .warning: Palette.attention
        case .error: Palette.danger
        }
    }
}
