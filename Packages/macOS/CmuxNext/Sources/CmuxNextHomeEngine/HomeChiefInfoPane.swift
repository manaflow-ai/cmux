import AppKit
import CmuxNextDesign

/// The Chief profile drawn as Messages' info pane (the right-side pane a conversation's name opens, macOS 26): a large
/// avatar on a disc, the name in bold under it, a row of round action buttons, the text tabs (Info · Backgrounds · Photos
/// in Messages; Details · Settings · Computer here), then inset groups of rows on rounded fills. One place for the pane's
/// measures, so the header, the tabs and every group read as one design (cmux issue 74459 follow-up: "everything should
/// look very native and designed like iMessage", and still change the settings).
nonisolated enum HomeChiefInfoPane {
    /// The avatar's side: Messages' info pane draws the conversation's picture this large over its name.
    static let avatarSize: CGFloat = 80
    /// The name under the avatar: emphasized and a step above the heading, as Messages titles the pane.
    @MainActor static var nameFont: NSFont { Typography.system(size: TypeScale.heading * 1.2, weight: TypeScale.emphasis) }
    /// A round action button's side and its glyph (Messages' call, video and mail circles).
    static let actionSide: CGFloat = 36
    static let actionSymbol: CGFloat = 15
    static let actionGap: CGFloat = 16
    /// A text tab's height; its corner is every button's (``Metrics/buttonCornerRadius``).
    static let tabHeight: CGFloat = 26
    static let tabPadding: CGFloat = 12
    static let tabGap: CGFloat = 4
    /// A group's corner, its rows' inset from its sides, and the space between two of its rows (the hairline runs
    /// through its middle): Messages' and System Settings' inset groups.
    static let groupCorner: CGFloat = 12
    static let groupPadding: CGFloat = 12
    static let groupRowGap: CGFloat = 14
    static let groupVerticalInset: CGFloat = 10
}

/// One round action of the info pane's header (Messages' call, video and mail circles): a glyph on a filled disc, its
/// name the tooltip and the accessibility label. Rest: the hover fill. Hover and press: the pressed fill. The keyboard's
/// focus ring follows the circle.
@MainActor
final class HomeChiefActionCircle: HomeChiefCardButton {
    init(label: String, symbol: String, identifier: String, target: AnyObject, action: Selector) {
        super.init(cornerRadius: HomeChiefInfoPane.actionSide / 2)  // radius-allow: Messages' round action is a circle
        self.target = target
        self.action = action
        title = ""
        imagePosition = .imageOnly
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: HomeChiefInfoPane.actionSymbol, weight: TypeScale.regular)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        setAccessibilityLabel(label)
        setAccessibilityIdentifier(identifier)
        themedToolTip = label
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: HomeChiefInfoPane.actionSide),
            heightAnchor.constraint(equalToConstant: HomeChiefInfoPane.actionSide),
        ])
        applyTheme()
    }

    override func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = (isHovering || isPressed ? Palette.pressedFill : Palette.hoverFill).cgColor
            contentTintColor = Palette.textPrimary
        }
    }
}

/// An SF Symbol glyph in the profile's groups (Coming Soon's computer): its frame is what it draws. A plain NSImageView
/// reports the symbol's alignment insets, so a stack measured the glyph shorter than it draws (19 of 31.5 pt) and the
/// glyph ran over the top of its group.
final class HomeChiefGlyphView: NSImageView {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
}
