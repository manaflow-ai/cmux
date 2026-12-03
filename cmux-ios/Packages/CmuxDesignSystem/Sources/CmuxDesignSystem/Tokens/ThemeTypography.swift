import SwiftUI

/// Type roles. Every role is a Dynamic Type text style in SF Pro; code is SF Mono.
public struct ThemeTypography: Sendable {
    public var screenTitle = Font.headline
    public var sidebarTitle = Font.title2.weight(.semibold)
    public var heroTitle = Font.title.weight(.bold)
    public var welcomeTitle = Font.title.weight(.semibold)
    public var welcomeWordmark = Font.title2.weight(.semibold)
    public var sheetTitle = Font.title3.weight(.semibold)
    public var emptyTitle = Font.headline
    public var body = Font.body
    public var rowTitle = Font.body
    public var rowSubtitle = Font.subheadline
    public var meta = Font.footnote
    public var chip = Font.subheadline.weight(.medium)
    public var callToAction = Font.headline
    public var sectionHeader = Font.footnote.weight(.semibold)
    public var codeBody = Font.system(.footnote, design: .monospaced)
    public var codeLabel = Font.footnote.weight(.medium)
    public var codeDigit = Font.system(.title2, design: .monospaced).weight(.medium)
    public var legal = Font.caption2
    /// Extra line spacing for prose set in `body`.
    public var bodyLineSpacing: CGFloat = 6

    public init() {}
}
