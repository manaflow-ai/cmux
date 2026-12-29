import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One archived chat in the Priority view's Archived fold: its title, then its folder and how long ago it was
/// archived at the right, on one line in the quieter ink an archived workspace row uses. The pointer over the row
/// swaps that tag for Restore; a click opens the chat, and the right-click menu is the App's menu for the chat
/// (`SidebarContextTarget.priorityChat`), which offers Restore for an archived chat. Also the fold's Show More row
/// (`showMore`), which only takes a click.
final class SidebarArchivedChatRowView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let isShowMore: Bool
        let isHovered: Bool
        let detailText: String
        let titleFont: NSFont
        let detailFont: NSFont
        let lineHeight: CGFloat
        let inset: CGFloat
        let textInset: CGFloat
        let space1: CGFloat
        let space2: CGFloat
    }

    private struct LayerKey: Equatable {
        let secondary: ColorKey
        let tertiary: ColorKey
        let hoverFill: ColorKey?
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    private(set) var chat: SidebarArchivedChat?
    var onAction: ((SidebarPriorityAction) -> Void)?

    private let title = ChromeLabel(labelWithString: "")
    private let detail = ChromeLabel(labelWithString: "")
    private let restore = SidebarIconButton(symbol: "arrow.uturn.backward", label: Strings.priorityRestore)
    struct LineHeightKey: Equatable {
        let font: NSFont
        let scale: CGFloat
    }

    struct DetailWidthKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

    private var pointerHover: PointerHover?
    private var isHovered = false { didSet { if isHovered != oldValue { needsLayout = true; needsDisplay = true } } }
    private(set) var cachedLineHeight: (key: LineHeightKey, height: CGFloat)?
    private(set) var cachedDetailWidth: (key: DetailWidthKey, width: CGFloat)?
    private var hasConfigured = false
    private var appliedLayoutKey: LayoutKey?
    private var appliedLayerKey: LayerKey?
    var measureDetailWidth: @MainActor (ChromeLabel) -> CGFloat = { $0.naturalSize.width }
    var onConfigureWrite: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingHead
        [title, detail, restore].forEach(addSubview)
        restore.isHidden = true
        restore.onPress = { [weak self] in
            guard let self, let chat = self.chat else { return }
            self.onAction?(.restore(chat.id))
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The row of `chat`, its archive age as of `now`.
    func configure(_ chat: SidebarArchivedChat, now: Date = Date()) {
        let age = chat.archivedAt.flatMap { SidebarPriorityRowView.elapsed(from: $0, to: now) }
        let nextDetail = Self.tagText(project: chat.project, age: age)
        if hasConfigured, self.chat == chat, title.stringValue == chat.title, detail.stringValue == nextDetail { return }
        hasConfigured = true
        self.chat = chat
        if title.stringValue != chat.title { title.stringValue = chat.title }
        if detail.stringValue != nextDetail {
            detail.stringValue = nextDetail
            cachedDetailWidth = nil
        }
        setAccessibilityLabel([chat.title, nextDetail.isEmpty ? nil : nextDetail].compactMap(\.self).joined(separator: ", "))
        appliedLayoutKey = nil
        onConfigureWrite?()
        needsLayout = true
        needsDisplay = true
    }

    /// The Show More row: `hidden` more archived chats wait past the page.
    func configureShowMore(hidden: Int) {
        let nextTitle = Strings.showMore(hidden)
        if hasConfigured, chat == nil, title.stringValue == nextTitle, detail.stringValue.isEmpty { return }
        hasConfigured = true
        chat = nil
        if title.stringValue != nextTitle { title.stringValue = nextTitle }
        if !detail.stringValue.isEmpty {
            detail.stringValue = ""
            cachedDetailWidth = nil
        }
        setAccessibilityLabel(nextTitle)
        appliedLayoutKey = nil
        onConfigureWrite?()
        needsLayout = true
        needsDisplay = true
    }

    /// "project · 2h", either part alone, or empty.
    static func tagText(project: String?, age: String?) -> String {
        [project, age].compactMap(\.self).joined(separator: " · ")
    }

    /// Every row of the fold (its header, a chat, Show More) is one sidebar row high.
    static var height: CGFloat { SidebarDensityTokens.rowHeight }

    private func currentLineHeight(font: NSFont) -> CGFloat {
        let key = LineHeightKey(font: font, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedLineHeight, cached.key == key { return cached.height }
        let height = ceil(font.boundingRectForFont.height)
        cachedLineHeight = (key, height)
        return height
    }

    private func currentDetailWidth(font: NSFont) -> CGFloat {
        let key = DetailWidthKey(text: detail.stringValue, font: font, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedDetailWidth, cached.key == key { return cached.width }
        let width = measureDetailWidth(detail)
        cachedDetailWidth = (key, width)
        return width
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = bounds, inset = SidebarStyle.horizontalInset
        let titleFont = chat == nil ? SidebarStyle.headerFont : SidebarStyle.titleFont
        let detailFont = SidebarStyle.subtitleFont
        let lineHeight = currentLineHeight(font: SidebarStyle.titleFont)
        let textInset = SidebarStyle.leadingTextX(leading: inset)
        let space1 = Metrics.space1
        let space2 = Metrics.space2
        let key = LayoutKey(
            size: b.size,
            isShowMore: chat == nil,
            isHovered: isHovered,
            detailText: detail.stringValue,
            titleFont: titleFont,
            detailFont: detailFont,
            lineHeight: lineHeight,
            inset: inset,
            textInset: textInset,
            space1: space1,
            space2: space2
        )
        if appliedLayoutKey == key { return }
        if title.font != titleFont { title.font = titleFont }
        if detail.font != detailFont { detail.font = detailFont }
        let y = (b.height - lineHeight) / 2
        var trailing = b.width - inset
        let showsRestore = isHovered && chat != nil
        if restore.isHidden != !showsRestore { restore.isHidden = !showsRestore }
        let detailHidden = showsRestore || detail.stringValue.isEmpty
        if detail.isHidden != detailHidden { detail.isHidden = detailHidden }
        if showsRestore {
            let restoreFrame = NSRect(x: trailing - lineHeight, y: y, width: lineHeight, height: lineHeight)
            if restore.frame != restoreFrame { restore.frame = restoreFrame }
            trailing = restoreFrame.minX - space1
        } else if !detailHidden {
            let width = min(currentDetailWidth(font: detailFont), max(0, trailing - textInset) * 0.45)
            let detailFrame = NSRect(x: trailing - width, y: y, width: width, height: lineHeight)
            if detail.frame != detailFrame { detail.frame = detailFrame }
            trailing = detailFrame.minX - space2
        }
        let titleFrame = NSRect(x: textInset, y: y, width: max(0, trailing - textInset), height: lineHeight)
        if title.frame != titleFrame { title.frame = titleFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        let cornerRadius = SidebarStyle.rowCornerRadius
        performWithTheme {
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let hoverFill = isHovered ? Palette.hoverFill : nil
            let key: LayerKey?
            if let secondaryKey = ColorKey(secondary),
               let tertiaryKey = ColorKey(tertiary) {
                let hoverKey = hoverFill.flatMap(ColorKey.init)
                if hoverFill == nil || hoverKey != nil {
                    key = LayerKey(secondary: secondaryKey, tertiary: tertiaryKey, hoverFill: hoverKey,
                                   cornerRadius: cornerRadius, scale: scale)
                } else {
                    key = nil
                }
            } else {
                key = nil
            }
            if let key, appliedLayerKey == key { return }
            title.textColor = secondary
            detail.textColor = tertiary
            if let layer {
                if layer.cornerRadius != cornerRadius { layer.cornerRadius = cornerRadius }
                ChromeHover.paint(layer, hoverFill, animated: window != nil)
            }
            appliedLayerKey = key
            onUpdateLayer?()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        if !restore.isHidden, restore.frame.contains(local) { return restore.hitTest(convert(local, to: restore)) ?? restore }
        return self
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        press()
    }

    override func mouseDown(with event: NSEvent) {}

    private func press() {
        if let chat { onAction?(.openArchived(chat.id)) } else { onAction?(.showMoreArchived) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let chat else { return nil }
        let sidebar = sequence(first: superview, next: { $0?.superview }).lazy.compactMap { $0 as? SidebarView }.first
        return NSMenu.withoutSystemItems(sidebar?.contextMenuProvider?(.priorityChat(chat.id)))
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let chat else { return super.accessibilityCustomActions() }
        return (super.accessibilityCustomActions() ?? []) + [
            NSAccessibilityCustomAction(name: Strings.priorityRestore) { [weak self] in
                self?.onAction?(.restore(chat.id))
                return self != nil
            },
        ]
    }
}
