import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One extension in the Extensions bubble, Chrome's legacy `ExtensionMenuItemView`
/// (`extensions_menu_item_view.cc`): the primary button (the extension's icon and its name; a click
/// runs the extension's action), the pin toggle, and the "more options" button with the extension's
/// context menu. Each button is a `HoverButton` with its own square highlight; the pin and more
/// buttons are 44 points square (a 20 point glyph in a 12 point border).
final class ExtensionsMenuItemView: NSView {
    let extensionID: String
    let primary: ExtensionsMenuHoverButton
    let pinButton: ExtensionsMenuHoverButton
    let moreButton: ExtensionsMenuHoverButton
    private(set) var info: BrowserExtensionInfo
    private(set) var access: ExtensionSiteAccess
    private(set) var isPinned: Bool
    private(set) var canPin: Bool
    private let style: ExtensionsMenuStyle

    var onRun: (() -> Void)?
    var onPin: ((Bool) -> Void)?
    var onMore: (() -> Void)?

    init(info: BrowserExtensionInfo, icon: NSImage?, access: ExtensionSiteAccess, canPin: Bool,
         style: ExtensionsMenuStyle = .standard) {
        extensionID = info.id
        self.info = info
        self.access = access
        isPinned = info.isPinned
        self.canPin = canPin
        self.style = style
        let iconLeading = style.iconCenter - style.extensionIcon / 2
        primary = ExtensionsMenuHoverButton(
            image: icon, imageSize: style.extensionIcon, imageBox: style.extensionIcon, title: info.name,
            insets: NSEdgeInsets(top: 0, left: iconLeading, bottom: 0, right: 8),
            imageLabelSpacing: style.labelLeading - iconLeading - style.extensionIcon, style: style, tint: nil
        )
        let border = (style.squareButton - style.buttonIcon) / 2
        let insets = NSEdgeInsets(top: border, left: border, bottom: border, right: border)
        pinButton = ExtensionsMenuHoverButton(image: NSImage.icon(.browserToolbarPin, size: style.buttonIcon),
                                              imageSize: style.buttonIcon, imageBox: style.buttonIcon, insets: insets, style: style)
        moreButton = ExtensionsMenuHoverButton(image: NSImage.icon(.browserToolbarMore, size: style.buttonIcon),
                                               imageSize: style.buttonIcon, imageBox: style.buttonIcon, insets: insets, style: style)
        super.init(frame: NSRect(x: 0, y: 0, width: style.width - style.inset * 2, height: style.rowHeight))
        for view in [primary, pinButton, moreButton] { addSubview(view) }
        primary.onPress = { [weak self] in self?.onRun?() }
        pinButton.onPress = { [weak self] in self?.togglePin() }
        moreButton.onPress = { [weak self] in self?.onMore?() }
        moreButton.themedToolTip = Strings.extensionMenuMoreTooltip
        setAccessibilityElement(false)
        apply(info, icon: icon, access: access, canPin: canPin)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Takes a new state of the same extension (a rename, a pin elsewhere, a new icon, another
    /// site) without rebuilding the row.
    func apply(_ info: BrowserExtensionInfo, icon: NSImage?, access: ExtensionSiteAccess, canPin: Bool) {
        self.info = info
        self.access = access
        self.canPin = canPin
        primary.titleLabel.stringValue = info.name
        primary.needsLayout = true
        primary.setImage(icon, size: style.extensionIcon)
        primary.setAccessibilityLabel(info.name)
        primary.setAccessibilityIdentifier(ExtensionsMenu.rowIdentifier(info.id))
        primary.isEnabled = info.isEnabled
        pinButton.setAccessibilityIdentifier(ExtensionsMenu.pinIdentifier(info.id))
        moreButton.setAccessibilityIdentifier(ExtensionsMenu.moreIdentifier(info.id))
        // Chrome names the more button after the extension; cmux says what it does too.
        moreButton.setAccessibilityLabel(String(format: Strings.extensionMoreFormat, info.name))
        pinButton.isHidden = !canPin
        setPinned(info.isPinned)
        needsLayout = true
    }

    /// Shows the pin state as Chrome does: unpinned is the pin ("keep") in the icon ink with the
    /// tooltip "Pin"; pinned is the crossed pin ("keep off") in Chrome's pin blue with "Unpin";
    /// "Pin {name}" / "Unpin {name}" names.
    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        pinButton.isSelected = pinned
        pinButton.setImage(NSImage.icon(pinned ? .browserToolbarUnpin : .browserToolbarPin, size: style.buttonIcon), size: style.buttonIcon)
        pinButton.themedToolTip = pinned ? Strings.extensionMenuUnpinTooltip : Strings.extensionMenuPinTooltip
        pinButton.setAccessibilityLabel(String(format: pinned ? Strings.extensionMenuUnpinAccessible : Strings.extensionMenuPinAccessible,
                                               info.name))
        pinButton.setAccessibilityValue(pinned ? 1 : 0)
    }

    /// The pin button: flips the state at once (the store confirms it), announces it as Chrome
    /// does, and keeps the bubble open.
    func togglePin() {
        let pinned = !isPinned
        setPinned(pinned)
        NSAccessibility.post(element: pinButton, notification: .announcementRequested, userInfo: [
            .announcement: pinned ? Strings.extensionMenuPinnedAnnouncement : Strings.extensionMenuUnpinnedAnnouncement,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
        onPin?(pinned)
    }

    /// The keyboard order of the row: primary, pin (when shown), more.
    var focusableButtons: [ExtensionsMenuHoverButton] {
        [primary] + (canPin ? [pinButton] : []) + [moreButton]
    }

    override func layout() {
        super.layout()
        let square = style.squareButton
        let y = (bounds.height - square) / 2
        var trailing = bounds.width
        for button in [moreButton, pinButton] where !button.isHidden {
            trailing -= square
            button.frame = NSRect(x: trailing, y: y, width: square, height: square)
        }
        primary.frame = NSRect(x: 0, y: 0, width: max(0, trailing), height: bounds.height)
    }

    /// Reads the hover again from the pointer (a menu shown from the row tracked the mouse).
    func refreshHover() {
        for button in [primary, pinButton, moreButton] { button.refreshHover() }
    }
}
