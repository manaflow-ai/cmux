import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One suggestion: 16 pt icon, then "title – host" on one line with the
/// host dimmed (``shownDetail(_:)``), the typed words or what the row adds to
/// them in the match weight (`OmniboxEmphasis`, Chrome's bolding). The one highlighted row
/// (keyboard or mouse, the state machine decides) gets a rounded gray fill
/// concentric with the card (`OmnibarStyle.rowCornerRadius`). The row itself only reports the pointer and clicks.
final class SuggestionRowView: NSView {
    var onClick: ((OmnibarInput.Disposition) -> Void)?
    /// Pointer inside (true) or leaving (false), at a screen point.
    var onPointer: ((Bool, CGPoint) -> Void)?
    var isHighlighted = false {
        didSet {
            guard oldValue != isHighlighted else { return }
            setAccessibilitySelected(isHighlighted)
            updateFill()
        }
    }
    var leadingIconCenter: CGFloat = 16 { didSet { if leadingIconCenter != oldValue { needsLayout = true } } }
    var textLeading: CGFloat = 33 { didSet { if textLeading != oldValue { needsLayout = true } } }

    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var title = ""
    private var detail = ""
    /// The parts of ``title`` and ``detail`` drawn in the match weight.
    private var emphasis: (title: [NSRange], detail: [NSRange]) = ([], [])
    private struct KindIconKey: Hashable { let kind: IconName, size: CGFloat }
    private struct ColorKey: Equatable {
        let red, green, blue, alpha: CGFloat
        init(_ c: NSColor) { red = c.redComponent; green = c.greenComponent; blue = c.blueComponent; alpha = c.alphaComponent }
    }
    private struct TextRenderKey: Equatable {
        let title: String, detail: String, titleEmphasis: [NSRange], detailEmphasis: [NSRange]
        let font: NSFont, matchFont: NSFont, detailFont: NSFont, primary: ColorKey, secondary: ColorKey
    }
    private static let kindIconCacheLimit = 16
    private var cachedKindIcons: [KindIconKey: NSImage] = [:]
    struct LayoutKey: Equatable {
        let bounds: NSRect, cornerRadius: CGFloat, iconSide: CGFloat, leadingIconCenter: CGFloat
        let textLeading: CGFloat, trailingPadding: CGFloat, labelHeight: CGFloat
    }
    private var renderedTextKey: TextRenderKey?
    private var cachedLabelHeight: (scale: CGFloat, height: CGFloat)?
    private(set) var appliedLayoutKey: LayoutKey?
    private(set) var appliedIconTint: CGColor?
    var resolveKindIcon: @MainActor (IconName, CGFloat) -> NSImage = { NSImage.icon($0, size: $1) }
    private var iconKind: IconName?
    /// The match shown now.
    private(set) var suggestion: BrowserSuggestion
    /// The site icon of a row that names a site (Chrome draws each match's favicon), from
    /// the address bar (`AddressBarView.rowFavicon`). Nil: kind glyphs only.
    var faviconSource: ((_ url: URL, _ fetching: Bool, _ onUpdate: @escaping @MainActor (NSImage) -> Void) async -> NSImage?)?
    /// The page whose icon shows (or loads) now, and the load.
    private var faviconURL: URL?
    private var faviconFetched = false
    private var faviconGeneration: UInt64 = 0
    private(set) var faviconTask: Task<Void, Never>?
    /// Called when this highlighted row finishes loading its site icon so the bar chip updates in sync.
    var onFaviconLoaded: (() -> Void)?
    /// True while the row draws a site icon instead of its kind glyph.
    private(set) var showsFavicon = false

    init(suggestion: BrowserSuggestion, detail: String? = nil,
         faviconSource: ((_ url: URL, _ fetching: Bool, _ onUpdate: @escaping @MainActor (NSImage) -> Void) async -> NSImage?)? = nil) {
        self.suggestion = suggestion
        self.faviconSource = faviconSource
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        icon.imageScaling = .scaleNone
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        addSubview(icon)
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilitySelected(false)
        show(suggestion, detail: detail, force: true)
        // A density or `browser.omnibar.*` size change while the card is open redraws the row's
        // text and glyph at the new size (the card re-lays out the rows' height).
        density.update { [weak self] in
            guard let self else { return }
            let iconSize = OmnibarStyle.iconSide
            if let iconKind, !showsFavicon { setKindIcon(iconKind, size: iconSize) }
            if showsFavicon, let image = icon.image { image.size = NSSize(width: iconSize, height: iconSize) }
            applyColors()
            needsLayout = true
        }
        density.start()
    }

    private let density = DensityBinding()

    /// Shows `suggestion` in this row, in place (Chromium
    /// `OmniboxResultView::SetMatch`): typing changes the rows' text, it
    /// never tears the card's views down. Touches only what changed.
    /// - Parameter detail: the dimmed text, as the list decides it (``shownDetails(_:)``); nil: this row's own
    ///   (``shownDetail(_:)``).
    func show(_ suggestion: BrowserSuggestion, detail listDetail: String? = nil, force: Bool = false) {
        let shown = listDetail ?? Self.shownDetail(suggestion)
        guard force || suggestion != self.suggestion || shown != detail else { return }
        self.suggestion = suggestion
        let kind: IconName = switch suggestion.kind {
        case .navigate: .browser
        case .search: .browserOmniboxSearch
        case .history: .history
        case .bookmark: .bookmark
        case .keyword: .extension
        case .switchToTab: .omnibarSwitchtab
        case .answer: .omnibarAnswer
        }
        let request = Self.siteIconRequest(suggestion)
        let page = request?.url
        let needsUpgradeFetch = request?.fetching == true && !faviconFetched && !showsFavicon
        if page != faviconURL || needsUpgradeFetch {
            faviconTask?.cancel()
            faviconTask = nil
            faviconGeneration &+= 1
            let generation = faviconGeneration
            if page != faviconURL {
                // Another page: its glyph until its icon arrives.
                faviconURL = page
                showsFavicon = false
                iconKind = nil
                faviconFetched = false
            }
            if let request, let source = faviconSource {
                faviconFetched = request.fetching
                // task-owner: this row; cancelled when the row shows another page or upgrades to fetch.
                faviconTask = Task { [weak self] in
                    let image = await source(request.url, request.fetching) { [weak self] fresh in
                        guard let self, self.faviconGeneration == generation, self.faviconURL == page else { return }
                        self.showFavicon(fresh)
                    }
                    guard !Task.isCancelled, let self, self.faviconGeneration == generation, self.faviconURL == page else { return }
                    self.faviconTask = nil
                    if let image { self.showFavicon(image) }
                }
            }
        }
        if kind != iconKind, !showsFavicon {
            iconKind = kind
            setKindIcon(kind, size: OmnibarStyle.iconSide)
        }
        setAccessibilityLabel([suggestion.title, shown].filter { !$0.isEmpty }.joined(separator: ", "))
        let marked = (OmniboxEmphasis.ranges(in: suggestion.title, for: suggestion), OmniboxEmphasis.ranges(in: shown, for: suggestion))
        guard force || suggestion.title != title || shown != detail || marked != emphasis else { return }
        title = suggestion.title
        detail = shown
        emphasis = marked
        applyColors()
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The dimmed text after a row's title: a page's host alone, nothing for a suggested search or the typed address
    /// (the glyph and the title say what they are), and
    /// an answer's or an extension's own text. A row names what it opens in as few words as it can (Lawrence
    /// 2026-11-21, "drastically simplify all parts of the UI"): no "Google Search" beside every query, no path.
    /// The search for the typed text itself names its engine, as Chrome's what-you-typed row does
    /// ("meaning – Google Search"): without it the card's first row read as a copy of the field (Lawrence 2026-12-07,
    /// "weird stuff in omnibar").
    static func shownDetail(_ suggestion: BrowserSuggestion) -> String {
        switch suggestion.kind {
        case .search: return suggestion.isWhatYouTyped ? suggestion.detail : ""
        case .navigate: return ""
        case .history, .bookmark, .switchToTab:
            // A page with no title shows its address as the title, the host first: no second host after it.
            let host = BrowserURLDisplay.restingText(for: suggestion.url)
            return suggestion.title.lowercased().hasPrefix(host.lowercased()) ? "" : host
        case .answer, .keyword: return suggestion.detail
        }
    }

    /// Each row's dimmed text, for the list as a whole: ``shownDetail(_:)``, except that page rows that would read the
    /// same (one title, one host: a site's pages often share a title) show their address without the scheme, so each
    /// row still says where it goes.
    static func shownDetails(_ suggestions: [BrowserSuggestion]) -> [String] {
        let details = suggestions.map(shownDetail)
        let lines = zip(suggestions, details).map { "\($0.title)\u{0}\($1)" }
        let repeated = Dictionary(lines.map { ($0, 1) }, uniquingKeysWith: +).filter { $0.value > 1 }
        return suggestions.indices.map { index in
            let suggestion = suggestions[index]
            guard repeated[lines[index]] != nil, !details[index].isEmpty else { return details[index] }
            switch suggestion.kind {
            case .history, .bookmark, .switchToTab: return BrowserURLDisplay.displayText(for: suggestion.url)
            case .search, .navigate, .answer, .keyword: return details[index]
            }
        }
    }

    /// Rows that name a web site show its site icon: history, bookmarks, open tabs and the typed address
    /// (Leo 2026-12-12: "we need to probably be having more favicons in our browser search results").
    /// Searches, answers and extension rows keep their glyph.
    static func showsSiteIcon(_ suggestion: BrowserSuggestion) -> Bool {
        guard [.history, .bookmark, .switchToTab, .navigate].contains(suggestion.kind),
              let scheme = suggestion.url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// The site icon a suggestion asks for, wherever it is drawn (its row, and the bar's chip while it is highlighted:
    /// `AddressBarView`), so the two never differ: its page, and whether a miss may fetch it. The typed address shows
    /// only an icon its site already has: its host may be half typed (never fetched). Nil: the kind glyph.
    static func siteIconRequest(_ suggestion: BrowserSuggestion) -> (url: URL, fetching: Bool)? {
        showsSiteIcon(suggestion) ? (suggestion.url, suggestion.kind != .navigate) : nil
    }

    private func showFavicon(_ image: NSImage) {
        let side = OmnibarStyle.iconSide
        let target = NSSize(width: side, height: side)
        let sized: NSImage
        if image.size == target {
            sized = image
        } else {
            sized = image.copy() as? NSImage ?? image
            sized.size = target
        }
        showsFavicon = true
        iconKind = nil
        icon.image = sized
        if isHighlighted { onFaviconLoaded?() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedLabelHeight = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let cornerRadius = OmnibarStyle.rowCornerRadius, side = OmnibarStyle.iconSide, trailing = OmnibarStyle.trailingPadding
        let scale = window?.backingScaleFactor ?? 2
        let height: CGFloat
        if let cached = cachedLabelHeight, cached.scale == scale {
            height = cached.height
        } else {
            height = label.intrinsicContentSize.height
            cachedLabelHeight = (scale, height)
        }
        let key = LayoutKey(bounds: bounds, cornerRadius: cornerRadius, iconSide: side, leadingIconCenter: leadingIconCenter,
                            textLeading: textLeading, trailingPadding: trailing, labelHeight: height)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = cornerRadius }
        let nextIconFrame = NSRect(x: (leadingIconCenter - side / 2).rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        if icon.frame != nextIconFrame { icon.frame = nextIconFrame }
        let nextLabelFrame = NSRect(x: textLeading, y: ((bounds.height - height) / 2).rounded(),
                                    width: max(0, bounds.width - textLeading - trailing), height: height)
        if label.frame != nextLabelFrame { label.frame = nextLabelFrame }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) { onPointer?(true, screenPoint(event)) }
    override func mouseMoved(with event: NSEvent) { onPointer?(true, screenPoint(event)) }
    override func mouseExited(with event: NSEvent) { onPointer?(false, screenPoint(event)) }
    override func mouseUp(with event: NSEvent) {
        if let disposition = clickDisposition(atWindowPoint: event.locationInWindow, flags: event.modifierFlags, button: 0) { onClick?(disposition) }
    }
    override func mouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
    }
    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        if let disposition = clickDisposition(atWindowPoint: event.locationInWindow, flags: event.modifierFlags, button: event.buttonNumber) { onClick?(disposition) }
    }
    func clickDisposition(atWindowPoint point: NSPoint, flags: NSEvent.ModifierFlags, button: Int) -> OmnibarInput.Disposition? {
        guard bounds.contains(convert(point, from: nil)) else { return nil }
        if button == 2 { return flags.contains(.shift) ? .newForegroundTab : .newBackgroundTab }
        return button == 0 ? OmnibarInput.Disposition(flags) : nil
    }
    override func accessibilityPerformPress() -> Bool { onClick?(.currentTab); return true }

    /// The event's location on screen. A tracking event is delivered to this
    /// row's window, so convert through it; `event.window` is nil when the
    /// event carries no window number (a window that has none yet).
    private func screenPoint(_ event: NSEvent) -> CGPoint {
        (event.window ?? window)?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    private func setKindIcon(_ kind: IconName, size: CGFloat) {
        let key = KindIconKey(kind: kind, size: size)
        let image = cachedKindIcons[key] ?? {
            let built = resolveKindIcon(kind, size)
            if cachedKindIcons.count >= Self.kindIconCacheLimit { cachedKindIcons.removeAll(keepingCapacity: true) }
            cachedKindIcons[key] = built
            return built
        }()
        if icon.image !== image { icon.image = image }
    }

    private func applyColors() {
        performWithTheme {
            let iconTint = OmnibarStyle.resultsIcon, iconTintCG = iconTint.cgColor
            if appliedIconTint != iconTintCG || icon.contentTintColor == nil {
                appliedIconTint = iconTintCG
                icon.contentTintColor = iconTint
            }
            let font = OmnibarStyle.font, match = OmnibarStyle.rowMatchFont, detailFont = OmnibarStyle.rowDetailFont
            let primary = Palette.textPrimary, secondary = Palette.textSecondary
            var resolvedPrimary: NSColor?, resolvedSecondary: NSColor?
            effectiveAppearance.performAsCurrentDrawingAppearance {
                resolvedPrimary = primary.usingColorSpace(.extendedSRGB)
                resolvedSecondary = secondary.usingColorSpace(.extendedSRGB)
            }
            let key = resolvedPrimary.flatMap { p in
                resolvedSecondary.map { s in
                    TextRenderKey(title: title, detail: detail, titleEmphasis: emphasis.title, detailEmphasis: emphasis.detail,
                                  font: font, matchFont: match, detailFont: detailFont, primary: ColorKey(p), secondary: ColorKey(s))
                }
            }
            if let key, renderedTextKey == key, label.attributedStringValue.length > 0 || (title.isEmpty && detail.isEmpty) {
                return
            }
            let text = NSMutableAttributedString(string: title, attributes: [.font: font, .foregroundColor: primary])
            for range in emphasis.title { text.addAttribute(.font, value: match, range: range) }
            if !detail.isEmpty {
                let separator = " – " as NSString
                let start = text.length + separator.length
                text.append(NSAttributedString(string: (separator as String) + detail, attributes: [
                    .font: detailFont,
                    .foregroundColor: secondary,
                ]))
                for range in emphasis.detail {
                    text.addAttribute(.font, value: match, range: NSRange(location: start + range.location, length: range.length))
                }
            }
            label.attributedStringValue = text
            renderedTextKey = key
            cachedLabelHeight = nil
        }
        updateFill()
    }

    private func updateFill() {
        performWithTheme {
            layer?.backgroundColor = (isHighlighted ? OmnibarStyle.rowSelectedFill : .clear).cgColor
        }
    }
}
