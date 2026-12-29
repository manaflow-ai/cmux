import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A row's pull requests (Claude desktop's Code tab): the pull request glyph, and the count when
/// there is more than one. Quiet in the secondary color; only failing checks, the state that needs
/// the person, turn it red (Leo 2026-10-21, "did we remove the pr things by default and also
/// redesign tehm to be better"). Hidden without pull requests. Hovering it opens the pull
/// requests' card (`SidebarPullRequestCard`), which says each one's state.
final class SidebarPullRequestBadgeView: NSView {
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

    private struct TintKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let glyphSize: CGFloat
        let space1: CGFloat
        let countHidden: Bool
        let countSize: CGSize
    }

    let glyph = NSImageView()
    private let count = SidebarRowView.label(font: SidebarStyle.badgeFont)
    private(set) var badge: SidebarPullRequestBadge?
    private var tracking: NSTrackingArea?
    private var hasConfigured = false
    private var renderedGlyphSize: CGFloat?
    private var cachedCountSize: (text: String, font: NSFont?, size: NSSize)?
    private var appliedTintKey: TintKey?
    private var appliedLayoutKey: LayoutKey?
    var resolveGlyph: @MainActor (CGFloat) -> NSImage? = { NSImage.icon(.gitPullrequest, size: $0) }
    var measureCountSize: @MainActor (ChromeLabel) -> NSSize = { $0.naturalSize }
    var onConfigureWrite: (@MainActor () -> Void)?
    var onTint: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.imageScaling = .scaleProportionallyDown
        count.font = SidebarStyle.badgeFont
        [glyph, count].forEach(addSubview)
        setAccessibilityElement(false) // the row's label says it (`Strings.pullRequests`)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ badge: SidebarPullRequestBadge?) {
        let glyphSize = Self.glyphSize
        if hasConfigured, self.badge == badge,
           badge == nil || (glyph.image != nil && renderedGlyphSize == glyphSize) {
            if !isHidden { tint() }
            return
        }
        hasConfigured = true
        self.badge = badge
        let nextHidden = badge == nil
        if isHidden != nextHidden { isHidden = nextHidden }
        // The row was reused or its pull requests changed under an open card: the card follows.
        if pointedAt, hoverCard.isShowing(for: self) {
            if let items = badge?.items, !items.isEmpty { showCard(items) } else { hoverCard.dismiss() }
        }
        if badge == nil { pointedAt = false }
        guard let badge else {
            appliedLayoutKey = nil
            onConfigureWrite?()
            return
        }
        if glyph.image == nil || renderedGlyphSize != glyphSize {
            let image = resolveGlyph(glyphSize)
            glyph.image = image
            renderedGlyphSize = image == nil ? nil : glyphSize
        }
        let nextText = String(badge.count)
        if count.stringValue != nextText {
            count.setString(nextText)
            cachedCountSize = nil
        }
        let countHidden = !Self.showsCount(badge)
        if count.isHidden != countHidden { count.isHidden = countHidden }
        appliedLayoutKey = nil
        onConfigureWrite?()
        tint()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// The badge's color, from the theme: the secondary text color, so a list of rows with pull
    /// requests stays quiet, and the danger color for failing checks, which need the person.
    static func color(_ status: SidebarPullRequestBadge.Status) -> NSColor { // theme-scoped
        switch status {
        case .failing: Palette.danger
        case .passing, .attention, .merged: Palette.textSecondary
        }
    }

    /// One pull request is the glyph alone; the count says there are several.
    static func showsCount(_ badge: SidebarPullRequestBadge) -> Bool { badge.count > 1 }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !isHidden { tint() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if !isHidden { tint() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if !isHidden { tint() }
    }

    func tint() {
        guard let badge else { return }
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let color = Self.color(badge.status)
            let key = ColorKey(color).map { TintKey(color: $0, scale: scale) }
            if let key, appliedTintKey == key { return }
            glyph.contentTintColor = color
            count.setColor(color)
            appliedTintKey = key
            onTint?()
        }
    }

    private static var glyphSize: CGFloat { SidebarStyle.subtitleFont.pointSize }

    // MARK: Hover card (`SidebarPullRequestCard`)

    private var hoverCard: SidebarPullRequestCardController { .shared }
    private var pointedAt = false
    /// The pull requests the badge lists while the pointer is on it and it shows (nil otherwise):
    /// what a card that waited out its delay opens with.
    var pointedItems: [SidebarPullRequestItem]? { pointedAt && !isHidden && alphaValue > 0 && window != nil ? badge?.items : nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // `.inVisibleRect` follows the view: made once. AppKit calls this for every row on every scroll tick.
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        // A badge that gave way to a hover control (alpha 0 under the ✕) opens no card from under it.
        guard alphaValue > 0, let items = badge?.items, !items.isEmpty else { return }
        pointedAt = true
        showCard(items)
    }

    /// In the app's one card window: a workspace card that shows morphs into this one.
    private func showCard(_ items: [SidebarPullRequestItem]) {
        guard let cards = ancestor(SidebarListView.self)?.hoverCard.coordinator else { return }
        let sidebar = ancestor(SidebarView.self)
        hoverCard.badgeEntered(self, items: items, cards: cards) { [weak sidebar] url in sidebar?.model.send(.openUpdateLink(url)) }
    }

    private func ancestor<T: NSView>(_ type: T.Type) -> T? {
        sequence(first: self as NSView, next: \.superview).lazy.compactMap { $0 as? T }.first
    }

    override func mouseExited(with event: NSEvent) { pointerLeft() }

    /// Ends the badge's hover: the pointer left, or the badge gave way to a hover control drawn on it.
    func pointerLeft() {
        guard pointedAt else { return }
        pointedAt = false
        hoverCard.badgeExited()
    }

    private func resolvedCountSize() -> NSSize {
        let text = count.stringValue
        let font = count.font
        if let cached = cachedCountSize, cached.text == text, cached.font == font { return cached.size }
        let size = measureCountSize(count)
        cachedCountSize = (text, font, size)
        return size
    }

    override var intrinsicContentSize: NSSize {
        // The count's frame holds its text and padding (`naturalSize`): the text alone clipped it.
        let text = resolvedCountSize(), height = ceil(max(Self.glyphSize, text.height))
        guard !count.isHidden else { return NSSize(width: ceil(Self.glyphSize), height: height) }
        return NSSize(width: ceil(Self.glyphSize + Metrics.space1 + text.width), height: height)
    }

    override func layout() {
        super.layout()
        let side = Self.glyphSize
        let space1 = Metrics.space1
        let text = count.isHidden ? .zero : resolvedCountSize()
        let key = LayoutKey(size: bounds.size, glyphSize: side, space1: space1, countHidden: count.isHidden, countSize: text)
        if appliedLayoutKey == key { return }
        let glyphFrame = NSRect(x: 0, y: (bounds.height - side) / 2, width: side, height: side)
        if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
        let countFrame = count.isHidden ? .zero
            : NSRect(x: side + space1, y: (bounds.height - text.height) / 2, width: ceil(text.width), height: ceil(text.height))
        if count.frame != countFrame { count.frame = countFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}

/// The Command-number of one of the first rows in the session tree: its digit in a small keycap,
/// quiet like the shortcut hints. Hidden without a digit.
final class SidebarKeycapView: NSView {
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

    private struct TintKey: Equatable {
        let text: ColorKey
        let border: ColorKey
        let borderWidth: CGFloat
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let textHeight: CGFloat
    }

    private let digit = SidebarRowView.label(font: SidebarStyle.badgeFont)
    private(set) var number: Int?
    private var hasConfigured = false
    private var cachedDigitHeight: (text: String, font: NSFont?, height: CGFloat)?
    private var appliedTintKey: TintKey?
    private var appliedLayoutKey: LayoutKey?
    var measureDigitHeight: @MainActor (ChromeLabel) -> CGFloat = { $0.intrinsicContentSize.height }
    var onConfigureWrite: (@MainActor () -> Void)?
    var onTint: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        digit.alignment = .center
        addSubview(digit)
        setAccessibilityElement(false) // Command-number is announced by the shortcut, not the row
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ number: Int?) {
        if hasConfigured, self.number == number { return }
        hasConfigured = true
        self.number = number
        let nextText = number.map(String.init) ?? ""
        if digit.stringValue != nextText {
            digit.setString(nextText)
            cachedDigitHeight = nil
            appliedLayoutKey = nil
        }
        onConfigureWrite?()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !isHidden { tint() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if !isHidden { tint() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if !isHidden { tint() }
    }

    func tint() {
        let scale = window?.backingScaleFactor ?? 2
        let borderWidth = Metrics.lineWidth(1)
        let cornerRadius = Metrics.controlCornerRadius
        performWithTheme {
            let textColor = Palette.textTertiary
            let separator = Palette.separator
            let key: TintKey?
            if let textKey = ColorKey(textColor), let borderKey = ColorKey(separator) {
                key = TintKey(text: textKey, border: borderKey, borderWidth: borderWidth, cornerRadius: cornerRadius, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedTintKey == key { return }
            digit.setColor(textColor)
            layer?.borderColor = separator.cgColor
            layer?.borderWidth = borderWidth
            layer?.cornerRadius = cornerRadius
            appliedTintKey = key
            onTint?()
        }
    }

    override var intrinsicContentSize: NSSize {
        let side = ceil(SidebarStyle.badgeFont.pointSize + Metrics.space2)
        return NSSize(width: side, height: side)
    }

    private func resolvedDigitHeight() -> CGFloat {
        let text = digit.stringValue
        let font = digit.font
        if let cached = cachedDigitHeight, cached.text == text, cached.font == font { return cached.height }
        let height = measureDigitHeight(digit)
        cachedDigitHeight = (text, font, height)
        return height
    }

    override func layout() {
        super.layout()
        let textHeight = resolvedDigitHeight()
        let key = LayoutKey(size: bounds.size, textHeight: textHeight)
        if appliedLayoutKey == key { return }
        let nextFrame = NSRect(x: 0, y: (bounds.height - textHeight) / 2, width: bounds.width, height: ceil(textHeight))
        if digit.frame != nextFrame { digit.frame = nextFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
