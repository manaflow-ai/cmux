import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One snoozed chat in the Priority view's Snoozed fold: leading moon glyph, title in quieter ink,
/// and a tabular wake time (`45m`, `6:00 PM`, `Mon 9 AM`, or `Until needed`) at the right.
/// Hover swaps the wake label for a Wake Now button; click opens the chat; right-click opens its menu.
final class SidebarSnoozedChatRowView: NSView {
    private(set) var chat: SidebarSnoozedChat?
    var onAction: ((SidebarPriorityAction) -> Void)?

    private let icon = DecorativeImageView()
    private let title = ChromeLabel(labelWithString: "")
    private let wakeLabel = ChromeLabel(labelWithString: "")
    private let wakeButton = SidebarIconButton(symbol: "sun.max", label: Strings.priorityWake)
    private var pointerHover: PointerHover?
    private var isHovered = false { didSet { if isHovered != oldValue { needsLayout = true; needsDisplay = true } } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        title.lineBreakMode = .byTruncatingTail
        wakeLabel.lineBreakMode = .byTruncatingHead
        icon.image = NSImage.icon(symbol: "moon.zzz", size: SidebarStyle.kindGlyphSize)
        [icon, title, wakeLabel, wakeButton].forEach(addSubview)
        wakeButton.isHidden = true
        wakeButton.onPress = { [weak self] in
            guard let self, let chat = self.chat else { return }
            self.onAction?(.wake(chat.id))
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(_ chat: SidebarSnoozedChat, now: Date = Date()) {
        self.chat = chat
        title.stringValue = chat.title
        let wake = SnoozeChoice.compactWakeLabel(until: chat.until, untilNeeded: chat.untilNeeded, now: now)
        wakeLabel.stringValue = wake
        setAccessibilityLabel([chat.title, wake].joined(separator: ", "))
        needsLayout = true
        needsDisplay = true
    }

    /// Refreshes the countdown label at `now`; returns true if its text changed.
    @discardableResult func tick(now: Date) -> Bool {
        guard let chat, !chat.untilNeeded else { return false }
        let next = SnoozeChoice.compactWakeLabel(until: chat.until, untilNeeded: false, now: now)
        guard next != wakeLabel.stringValue else { return false }
        wakeLabel.stringValue = next
        needsLayout = true
        return true
    }

    static var height: CGFloat { SidebarDensityTokens.rowHeight }

    override func layout() {
        super.layout()
        let b = bounds, inset = SidebarStyle.horizontalInset
        title.font = SidebarStyle.titleFont
        let subSize = SidebarStyle.subtitleFont.pointSize
        wakeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: subSize, weight: .regular)
        let lineHeight = ceil(SidebarStyle.titleFont.boundingRectForFont.height)
        let y = (b.height - lineHeight) / 2
        let iconSide = SidebarStyle.kindGlyphSize
        icon.frame = NSRect(x: SidebarStyle.iconColumnCenterX(leading: inset) - iconSide / 2,
                            y: (b.height - iconSide) / 2, width: iconSide, height: iconSide)
        let textInset = SidebarStyle.leadingTextX(leading: inset)
        var trailing = b.width - inset
        let showsWake = isHovered && chat != nil
        wakeButton.isHidden = !showsWake
        wakeLabel.isHidden = showsWake || wakeLabel.stringValue.isEmpty
        if showsWake {
            wakeButton.frame = NSRect(x: trailing - lineHeight, y: y, width: lineHeight, height: lineHeight)
            trailing = wakeButton.frame.minX - Metrics.space1
        } else if !wakeLabel.isHidden {
            let width = min(wakeLabel.naturalSize.width, max(0, trailing - textInset) * 0.45)
            wakeLabel.frame = NSRect(x: trailing - width, y: y, width: width, height: lineHeight)
            trailing = wakeLabel.frame.minX - Metrics.space2
        }
        title.frame = NSRect(x: textInset, y: y, width: max(0, trailing - textInset), height: lineHeight)
    }

    override func updateLayer() {
        performWithTheme {
            icon.contentTintColor = Palette.textTertiary
            title.textColor = Palette.textSecondary
            wakeLabel.textColor = Palette.textTertiary
            if let layer {
                layer.cornerRadius = SidebarStyle.rowCornerRadius
                ChromeHover.paint(layer, isHovered ? Palette.hoverFill : nil, animated: window != nil)
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        if !wakeButton.isHidden, wakeButton.frame.contains(local) {
            return wakeButton.hitTest(convert(local, to: wakeButton)) ?? wakeButton
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)), let chat else { return }
        onAction?(.openSnoozed(chat.id))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let chat else { return nil }
        let sidebar = sequence(first: superview, next: { $0?.superview }).lazy.compactMap { $0 as? SidebarView }.first
        return NSMenu.withoutSystemItems(sidebar?.contextMenuProvider?(.priorityChat(chat.id)))
    }

    override func accessibilityPerformPress() -> Bool {
        guard let chat else { return false }
        onAction?(.openSnoozed(chat.id))
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let chat else { return super.accessibilityCustomActions() }
        return (super.accessibilityCustomActions() ?? []) + [
            NSAccessibilityCustomAction(name: Strings.priorityWake) { [weak self] in
                self?.onAction?(.wake(chat.id))
                return self != nil
            },
        ]
    }
}
