import AppKit
import CmuxAgentBrands
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextSettings
import Foundation

/// What one native chat history block draws: the session tree's Pinned or Earlier chats of
/// `SidebarChatHistoryState`, with the sidebar's layout metrics.
struct SidebarChatHistoryBlock: Equatable {
    struct Row: Equatable {
        var id: String
        var title: String
        /// The chat's age ("12m", `SidebarChatsDesign.age`).
        var meta: String?
        var harness: String?
        /// A harness no brand mark knows: its generic mark's stable group color (`GroupColor.unset(id:)`).
        var fallbackColor: GroupColor?
    }

    enum Tail: String, Equatable { case more, loading }

    var part: SidebarChatHistoryHost.Part
    var folded: Bool
    var rows: [Row]
    var tail: Tail?
    var headerHeight: CGFloat
    var rowHeight: CGFloat
    var rowSpacing: CGFloat

    var stride: CGFloat { rowHeight + rowSpacing }

    /// The `part` block of `state` at `metrics`; `now` dates the ages. Built in the sidebar's theme.
    @MainActor
    init(part: SidebarChatHistoryHost.Part, state: SidebarChatHistoryState, metrics m: SidebarLayoutMetrics, now: Date) {
        self.part = part
        let earlier = part == .earlier
        folded = earlier && state.earlierFolded
        let chats = folded ? [] : (earlier ? state.earlier : state.pinned)
        rows = chats.map { chat in
            Row(id: chat.id, title: chat.title, meta: SidebarChatsDesign.age(from: chat.updatedAt, to: now),
                harness: chat.harness,
                fallbackColor: chat.harness.flatMap { AgentBrandCatalog.brand(for: $0) == nil ? GroupColor.unset(id: $0) : nil })
        }
        tail = !earlier || folded ? nil : state.showsLoading ? .loading : state.hasMore ? .more : nil
        headerHeight = m.sectionHeaderHeight
        rowHeight = m.rowHeight
        rowSpacing = m.rowSpacing
    }

    /// The block's height in points, matching `SidebarChatHistoryState.pinnedHeight` / `earlierHeight`.
    var height: CGFloat {
        if folded { return headerHeight }
        return headerHeight + CGFloat(rows.count + (tail == nil ? 0 : 1)) * stride
    }
}

/// One native chat history row: harness mark (or fallback account icon), title, and age on the right.
@MainActor
final class SidebarChatHistoryRowView: NSView {
    var onOpen: ((String) -> Void)?
    var onMenu: ((String) -> NSMenu?)?
    private(set) var row: SidebarChatHistoryBlock.Row?
    private var quiet = false
    private let iconView = NSImageView()
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let metaLabel = ChromeLabel(labelWithString: "")
    private lazy var hover = ChromeHover(self, behindContent: true)
    private var pressInside = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        iconView.imageScaling = .scaleProportionallyDown
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        metaLabel.lineBreakMode = .byClipping
        metaLabel.maximumNumberOfLines = 1
        metaLabel.alignment = .right
        [iconView, titleLabel, metaLabel].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        hover.followPointer(onChange: { [weak self] in self?.refreshHover() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func resetForReuse() {
        pressInside = false
        hover.state.pressed = false
        hover.state.hovering = false
        hover.refresh(animated: false)
    }

    func refreshAppearance() {
        updateIcon()
        applyColors()
        needsLayout = true
    }

    private func updateIcon() {
        guard let harness = row?.harness else {
            iconView.image = nil
            return
        }
        let side = SidebarStyle.kindGlyphSize
        if let brand = AgentBrandCatalog.brand(for: harness),
           let mark = AgentBrandCatalog.templateImage(brand: brand.rawValue, size: side) {
            iconView.image = mark
        } else {
            iconView.image = NSImage.icon(.account, size: side)
        }
    }

    func configure(_ row: SidebarChatHistoryBlock.Row, quiet: Bool) {
        self.row = row
        self.quiet = quiet
        titleLabel.stringValue = row.title
        metaLabel.stringValue = row.meta ?? ""
        metaLabel.isHidden = row.meta == nil
        iconView.isHidden = row.harness == nil
        updateIcon()
        let axLabel = row.meta.map { "\(row.title), \($0)" } ?? row.title
        setAccessibilityLabel(axLabel)
        setAccessibilityIdentifier("cmux.sidebar.chatHistory.\(row.id)")
        applyColors()
        needsLayout = true
    }

    private func refreshHover() {
        hover.cornerRadius = SidebarStyle.rowCornerRadius
        hover.refresh(animated: false)
    }

    private func applyColors() {
        performWithTheme {
            titleLabel.font = SidebarStyle.titleFont
            titleLabel.textColor = quiet ? Palette.textSecondary : SidebarStyle.titleInk
            metaLabel.font = SidebarStyle.subtitleFont
            metaLabel.textColor = Palette.textTertiary
            if let fallback = row?.fallbackColor {
                iconView.contentTintColor = fallback.markColor
            } else {
                iconView.contentTintColor = Palette.textSecondary
            }
        }
        refreshHover()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let leading = SidebarStyle.titleLeading
        let iconBox = SidebarStyle.iconColumnBox
        let hasIcon = !iconView.isHidden
        if hasIcon {
            let glyph = SidebarStyle.kindGlyphSize
            let boxX = leading + (iconBox - glyph) / 2
            iconView.frame = NSRect(x: boxX, y: floor((h - glyph) / 2), width: glyph, height: glyph)
        }
        let textX = SidebarStyle.titleTextX(leading: leading, iconSide: hasIcon ? iconBox : 0)
        let edge = Metrics.space2
        var titleMaxX = w - edge
        if !metaLabel.isHidden {
            let metaW = ceil(metaLabel.naturalSize.width)
            let metaH = ceil(metaLabel.font?.boundingRectForFont.height ?? 12)
            let metaX = max(textX, w - edge - metaW)
            metaLabel.frame = NSRect(x: metaX, y: floor((h - metaH) / 2), width: max(0, w - edge - metaX), height: metaH)
            titleMaxX = max(textX, metaX - edge)
        }
        let titleH = ceil(titleLabel.font?.boundingRectForFont.height ?? 14)
        titleLabel.frame = NSRect(x: textX, y: floor((h - titleH) / 2), width: max(0, titleMaxX - textX), height: titleH)
        hover.cornerRadius = SidebarStyle.rowCornerRadius
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard superview != nil, frame.contains(point) else { return nil }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let id = row?.id else { return nil }
        return NSMenu.withoutSystemItems(onMenu?(id))
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        pressInside = true
        hover.state.pressed = true
        refreshHover()
    }

    override func mouseUp(with event: NSEvent) {
        let clicked = pressInside
        pressInside = false
        hover.state.pressed = false
        refreshHover()
        guard clicked, let id = row?.id, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onOpen?(id)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let id = row?.id else { return false }
        onOpen?(id)
        return true
    }
}

/// The Earlier block's tail row ("Show More" button or quiet "Loading chats…" status).
@MainActor
final class SidebarChatHistoryTailView: NSView {
    var onMore: (() -> Void)?
    private let label = ChromeLabel(labelWithString: "")
    private lazy var hover = ChromeHover(self, behindContent: true)
    private var tail: SidebarChatHistoryBlock.Tail = .more
    private var pressInside = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
        setAccessibilityElement(true)
        hover.followPointer(onChange: { [weak self] in self?.refreshHover() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(_ tail: SidebarChatHistoryBlock.Tail) {
        self.tail = tail
        let title = tail == .more ? Strings.chatHistoryShowMore : Strings.chatHistoryLoading
        label.stringValue = title
        setAccessibilityLabel(title)
        setAccessibilityRole(tail == .more ? .button : .staticText)
        setAccessibilityEnabled(tail == .more)
        applyColors()
        needsLayout = true
    }

    private func refreshHover() {
        hover.cornerRadius = SidebarStyle.rowCornerRadius
        hover.state.hovering = tail == .more && hover.state.hovering
        hover.refresh(animated: false)
    }

    private func applyColors() {
        performWithTheme {
            label.font = SidebarStyle.titleFont
            label.textColor = tail == .more ? Palette.textSecondary : Palette.textTertiary
        }
        refreshHover()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        let x = SidebarStyle.titleTextX(leading: SidebarStyle.titleLeading, iconSide: 0)
        let h = ceil(label.font?.boundingRectForFont.height ?? 14)
        label.frame = NSRect(x: x, y: floor((bounds.height - h) / 2), width: max(0, bounds.width - x - Metrics.space2), height: h)
        hover.cornerRadius = SidebarStyle.rowCornerRadius
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard superview != nil, frame.contains(point) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard tail == .more else { return }
        pressInside = true
        hover.state.pressed = true
        refreshHover()
    }

    override func mouseUp(with event: NSEvent) {
        let clicked = pressInside
        pressInside = false
        hover.state.pressed = false
        refreshHover()
        guard clicked, tail == .more, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onMore?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard tail == .more else { return false }
        onMore?()
        return true
    }
}
