import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One suggestion as Chrome 156's WebUI popup draws it (`cr-searchbox-match`, `OmnibarStyle.ChromePopup`): a 40 pt row,
/// a 28 pt icon box 16 in, the text 12 after it. Contents first, then " - " and the description, dimmed: a page's title
/// and its URL in blue, the verbatim search's "Google Search"; text the person did not type is bold in a search, text
/// they typed is bold in a page (Chrome's match classifications, ``content(for:input:)``). The selected row (the
/// keyboard's, the state machine decides) and the hovered row take Chrome's fill, flat at the leading edge and round at
/// the trailing one; the selected row also shows Chrome's blue focus bar on its leading edge. The row itself only
/// reports the pointer and clicks.
final class SuggestionRowView: NSView {
    var onClick: ((NSEvent.ModifierFlags) -> Void)?
    /// Pointer inside (true) or leaving (false), at a screen point.
    var onPointer: ((Bool, CGPoint) -> Void)?
    /// The keyboard's selection: fill and focus bar.
    var isHighlighted = false {
        didSet {
            guard oldValue != isHighlighted else { return }
            setAccessibilitySelected(isHighlighted)
            updateFill()
        }
    }
    /// The pointer is over the row: fill only (Chrome's `:hover`).
    var isHovered = false {
        didSet { if oldValue != isHovered { updateFill() } }
    }

    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    private let focusBar = CALayer()
    private var tracking: NSTrackingArea?
    private var input = ""
    /// The text drawn now (``content(for:input:)`` of the shown match).
    private var shownContent = Content(contents: [], description: [])
    private var iconKind: IconName?
    /// The match shown now.
    private(set) var suggestion: BrowserSuggestion
    /// The site icon of a page row (Chrome draws each match's favicon), from
    /// the address bar (`AddressBarView.rowFavicon`). Nil: kind glyphs only.
    var faviconSource: ((URL) async -> NSImage?)?
    /// The page whose icon shows (or loads) now, and the load.
    private var faviconURL: URL?
    private(set) var faviconTask: Task<Void, Never>?
    /// True while the row draws a site icon instead of its kind glyph.
    private(set) var showsFavicon = false

    init(suggestion: BrowserSuggestion, faviconSource: ((URL) async -> NSImage?)? = nil) {
        self.suggestion = suggestion
        self.faviconSource = faviconSource
        super.init(frame: .zero)
        wantsLayer = true
        // Chrome's CSS radius is circular; the row clips the focus bar at its leading edge.
        layer?.cornerCurve = .circular
        layer?.masksToBounds = true
        layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        focusBar.isHidden = true
        layer?.addSublayer(focusBar)
        icon.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        addSubview(icon)
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilitySelected(false)
        show(suggestion, force: true)
        // A density or `browser.omnibar.*` size change while the card is open redraws the row's
        // text and glyph at the new size (the card re-lays out the rows' height).
        density.update { [weak self] in
            guard let self else { return }
            if let iconKind, !showsFavicon { icon.image = NSImage.icon(iconKind, size: Self.iconSide) }
            applyColors()
            needsLayout = true
        }
        density.start()
    }

    private let density = DensityBinding()

    /// The rows' glyph and favicon side: Chrome's 16, at this density.
    static var iconSide: CGFloat { OmnibarStyle.popup(OmnibarStyle.ChromePopup.iconSize) }

    /// Shows `suggestion` in this row, in place (Chromium `OmniboxResultView::SetMatch`): typing changes the rows' text,
    /// it never tears the card's views down. Touches only what changed.
    /// - Parameter input: what the person typed, which the text's bold follows.
    func show(_ suggestion: BrowserSuggestion, input: String = "", force: Bool = false) {
        guard force || suggestion != self.suggestion || input != self.input else { return }
        self.suggestion = suggestion
        self.input = input
        let kind: IconName = switch suggestion.kind {
        case .navigate: .browser
        case .search: .browserOmniboxSearch
        case .history: .history
        case .bookmark: .bookmark
        case .keyword: .extension
        case .switchToTab: .omnibarSwitchtab
        case .answer: .omnibarAnswer
        }
        let page = Self.showsSiteIcon(suggestion) ? suggestion.url : nil
        if page != faviconURL {
            // Another page: its glyph until its icon arrives.
            faviconURL = page
            faviconTask?.cancel()
            faviconTask = nil
            showsFavicon = false
            iconKind = nil
            if let page, let source = faviconSource {
                // task-owner: this row; cancelled when the row shows another page.
                faviconTask = Task { [weak self] in
                    let image = await source(page)
                    guard !Task.isCancelled, let self, self.faviconURL == page, let image else { return }
                    self.showFavicon(image)
                }
            }
        }
        if kind != iconKind, !showsFavicon {
            iconKind = kind
            icon.image = NSImage.icon(kind, size: Self.iconSide)
        }
        let content = Self.content(for: suggestion, input: input)
        shownContent = content
        setAccessibilityLabel([content.contents.map(\.text).joined(), content.description.map(\.text).joined()]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        applyColors()
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Content (Chrome's match classifications)

    /// One classified run of a row's text (`ACMatchClassification`): plain, matched (bold), URL (blue) or dimmed.
    struct Run: Equatable {
        var text: String
        var match = false
        var url = false
        var dim = false
    }

    /// A row's text: its contents, then (when there is any) " - " and its description, as Chrome's
    /// `cr-searchbox-match` lays them out (`#contents`, `#separator`, `#description`).
    struct Content: Equatable {
        var contents: [Run]
        var description: [Run]
    }

    /// Chrome's text for `suggestion` while `input` is typed:
    /// - a search: the query, the part not typed bold (`SearchSuggestionParser::ClassifyMatchContents`); the verbatim
    ///   search's description is its engine ("Google Search", `IDS_AUTOCOMPLETE_SEARCH_DESCRIPTION`), dimmed.
    /// - a page (history, bookmark, open tab): its title, then its URL in blue, the typed terms bold in both
    ///   (`ClassifyTermMatches`); a page with no title shows its URL alone.
    /// - the typed address: its URL in blue, the typed part bold.
    /// - an answer or an extension's suggestion: its text, then its own description, dimmed.
    static func content(for suggestion: BrowserSuggestion, input: String) -> Content {
        let terms = input.split(whereSeparator: \.isWhitespace).map(String.init)
        switch suggestion.kind {
        case .search:
            return Content(contents: searchRuns(suggestion.title, input: input),
                           description: suggestion.detail.isEmpty ? [] : [Run(text: suggestion.detail, dim: true)])
        case .navigate:
            return Content(contents: termRuns(displayURL(suggestion.url), terms: terms, url: true), description: [])
        case .history, .bookmark, .switchToTab:
            let url = displayURL(suggestion.url)
            let title = suggestion.title.trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty, title != url else { return Content(contents: termRuns(url, terms: terms, url: true), description: []) }
            return Content(contents: termRuns(title, terms: terms, url: false), description: termRuns(url, terms: terms, url: true))
        case .answer, .keyword:
            return Content(contents: [Run(text: suggestion.title)],
                           description: suggestion.detail.isEmpty ? [] : [Run(text: suggestion.detail, dim: true)])
        }
    }

    /// The URL as Chrome's popup formats it (`AutocompleteMatch::GetFormatTypes`): no `https://` or `http://`, no `www.`,
    /// no trailing slash on a bare host.
    static func displayURL(_ url: URL) -> String {
        let text = BrowserURLDisplay.displayText(for: url)
        let scheme = url.scheme?.lowercased()
        guard scheme == "http", text.lowercased().hasPrefix("http://") else { return text }
        return String(text.dropFirst("http://".count))
    }

    /// A search: the typed text plain, the rest bold; no bold when the query is what was typed or does not contain it.
    static func searchRuns(_ query: String, input: String) -> [Run] {
        let typed = input.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty, let found = query.range(of: typed, options: [.caseInsensitive]),
              query.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(typed) != .orderedSame else {
            return [Run(text: query)]
        }
        var runs: [Run] = []
        if found.lowerBound > query.startIndex { runs.append(Run(text: String(query[..<found.lowerBound]), match: true)) }
        runs.append(Run(text: String(query[found])))
        if found.upperBound < query.endIndex { runs.append(Run(text: String(query[found.upperBound...]), match: true)) }
        return runs
    }

    /// `text` with each typed term bold where it starts a word (a URL: anywhere), as Chrome marks a page's matched terms.
    static func termRuns(_ text: String, terms: [String], url: Bool) -> [Run] {
        var bold = [Bool](repeating: false, count: text.utf16.count)
        let source = text as NSString
        for term in terms where !term.isEmpty {
            var searchRange = NSRange(location: 0, length: source.length)
            while searchRange.length > 0 {
                let found = source.range(of: term, options: [.caseInsensitive], range: searchRange)
                // A term of ignorable code points (U+200B) can match zero characters: stop, never loop.
                guard found.location != NSNotFound, found.length > 0 else { break }
                let atWordStart = found.location == 0
                    || !(CharacterSet.alphanumerics.contains(UnicodeScalar(source.character(at: found.location - 1)) ?? " "))
                if url || atWordStart {
                    for index in found.location..<NSMaxRange(found) { bold[index] = true }
                }
                searchRange = NSRange(location: NSMaxRange(found), length: source.length - NSMaxRange(found))
            }
        }
        guard !bold.isEmpty else { return [Run(text: text, url: url)] }
        var runs: [Run] = []
        var start = 0
        for index in 1...bold.count where index == bold.count || bold[index] != bold[start] {
            runs.append(Run(text: source.substring(with: NSRange(location: start, length: index - start)), match: bold[start], url: url))
            start = index
        }
        return runs
    }

    /// Rows that name a known web page show its site icon: history,
    /// bookmarks and open tabs. The typed address keeps its globe (Chrome
    /// too), so a half-typed host is never fetched; searches, answers and
    /// extension rows keep their glyph.
    static func showsSiteIcon(_ suggestion: BrowserSuggestion) -> Bool {
        guard [.history, .bookmark, .switchToTab].contains(suggestion.kind),
              let scheme = suggestion.url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func showFavicon(_ image: NSImage) {
        showsFavicon = true
        iconKind = nil
        icon.image = image
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let p = OmnibarStyle.popup
        layer?.cornerRadius = OmnibarStyle.rowCornerRadius
        // The icon centered in its 28 pt box, 16 in from the row's leading edge.
        let side = Self.iconSide
        let box = p(OmnibarStyle.ChromePopup.iconBox)
        let iconX = p(OmnibarStyle.ChromePopup.rowLeadingPadding) + (box - side) / 2
        icon.frame = NSRect(x: iconX.rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        let textX = p(OmnibarStyle.ChromePopup.rowLeadingPadding) + box + p(OmnibarStyle.ChromePopup.textLeadingPadding)
        let textEnd = bounds.width - p(OmnibarStyle.ChromePopup.rowTrailingPadding) - p(OmnibarStyle.ChromePopup.textTrailingPadding)
        let height = label.intrinsicContentSize.height
        // A label cell draws its text 2 pt inside its frame (`rowLabelTextInset`).
        label.frame = NSRect(x: textX - OmnibarStyle.rowLabelTextInset, y: ((bounds.height - height) / 2).rounded(),
                             width: max(0, textEnd - textX + OmnibarStyle.rowLabelTextInset), height: height)
        // Chrome's focus bar: 7 wide, its center on the leading edge (-3), so the row shows 4 of it.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusBar.frame = NSRect(x: p(OmnibarStyle.ChromePopup.focusBarInset), y: 0, width: p(OmnibarStyle.ChromePopup.focusBarWidth),
                                height: bounds.height)
        focusBar.cornerRadius = p(OmnibarStyle.ChromePopup.focusBarRadius)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onPointer?(true, screenPoint(event)) }
    override func mouseMoved(with event: NSEvent) { onPointer?(true, screenPoint(event)) }
    override func mouseExited(with event: NSEvent) { onPointer?(false, screenPoint(event)) }
    override func mouseUp(with event: NSEvent) { onClick?(event.modifierFlags) }
    override func mouseDown(with event: NSEvent) {}
    override func accessibilityPerformPress() -> Bool { onClick?([]); return true }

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

    // MARK: Colors

    private func applyColors() {
        let content = shownContent
        performWithTheme {
            icon.contentTintColor = OmnibarStyle.resultsIcon
            let text = NSMutableAttributedString()
            func append(_ run: Run) {
                let color = run.url ? OmnibarStyle.resultsURL : run.dim ? OmnibarStyle.resultsTextDimmed : OmnibarStyle.resultsText
                text.append(NSAttributedString(string: run.text, attributes: [
                    .font: run.match ? OmnibarStyle.rowMatchFont : OmnibarStyle.rowFont,
                    .foregroundColor: color,
                ]))
            }
            content.contents.forEach(append)
            if !content.description.isEmpty {
                // Chrome's `searchboxSeparator` (`IDS_AUTOCOMPLETE_MATCH_DESCRIPTION_SEPARATOR`), dimmed.
                append(Run(text: " - ", dim: true))
                content.description.forEach(append)
            }
            label.attributedStringValue = text
        }
        updateFill()
    }

    private func updateFill() {
        // The fill and the focus bar move together, at once (a standalone layer would fade its change over 0.25 s).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        performWithTheme {
            layer?.backgroundColor = (isHighlighted || isHovered ? OmnibarStyle.rowSelectedFill : .clear).cgColor
            focusBar.backgroundColor = OmnibarStyle.resultsFocusBar.cgColor
        }
        focusBar.isHidden = !isHighlighted
        CATransaction.commit()
    }
}
