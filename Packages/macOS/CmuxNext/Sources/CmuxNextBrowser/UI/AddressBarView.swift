public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The omnibar, drawn by `OmnibarStyle`: a gray
/// 8 pt pill with a page-info chip, the compact URL with the host at full
/// strength, and on focus the full URL, all selected. While suggestions show,
/// the bar turns into the top of a white card that continues as the dropdown.
/// Behavior is one state machine (`OmnibarReducer`, run by
/// `OmnibarController`); this view only turns AppKit events into
/// `OmnibarInput` and draws the bar and chip from the state.
public final class AddressBarView: NSView {
    /// Editing began or ended. The chrome loads a committed URL; the App
    /// decides where focus goes.
    public var onEvent: ((OmnibarEvent) -> Void)?

    /// The page-info button was pressed (click, Space or Return on it).
    /// The chrome opens or closes the page info bubble, anchored at
    /// `pageInfoAnchor`.
    public var onPageInfo: (() -> Void)? {
        get { chip.onPress }
        set { chip.onPress = newValue }
    }

    /// The page-info button, for anchoring the bubble.
    public var pageInfoAnchor: NSView { chip }

    var displayRegistration: CancellableTracking? // ``followDisplay()``'s armed tracking, cancelled by the next one
    public var suggestionEngine: OmniboxSuggestionEngine {
        didSet {
            controller.send(.searchEngineChanged)
            if suggestionEngine !== oldValue { followDisplay() }
        }
    }

    let pill = OmnibarPillView()
    private let backdrop = OmnibarCardTopView()
    /// The bar's card top is drawn (tests: it goes with the card).
    var debugCardTopShown: Bool { !backdrop.isHidden }
    /// The card top's reach above the bar (`OmnibarStyle.cardTopOutset(bar:)`), measured at each layout from where the
    /// bar sits in its window.
    private lazy var backdropTop = backdrop.topAnchor.constraint(equalTo: topAnchor)
    let chip = PageInfoChipButton()
    let field = AddressField()
    private let machineBadgeView = MachineBadgeView()
    let starButton = BookmarkStarButton()
    let zoomButton = OmnibarZoomButton()
    let annotateButton = AnnotatePageButton(), egressButton = CloudEgressButton() // the egress switch: a Cloud browser's
    /// Whether the page on screen can be annotated (`setAnnotatePage`).
    var annotatePageAvailable = false
    /// The trailing badges (browser focus mode, machine, bookmark star); hidden ones take no room. The tab's
    /// browser profile is the toolbar's profile button, outside the bar (`BrowserToolbarButtonsView.profileBadge`).
    let focusModeBadgeView = FocusModeBadgeView()
    private var focusModeBadgeWanted = false; private var focusModeBadgeGeneration = 0
    private var badgeWidths: OmnibarNarrowFit.Widths? // the last measure's (``updateBadgeSpace()``)
    /// Whether a narrow bar folds, instead of ``OmnibarNarrowFit/setting`` (tests).
    var foldsWhenNarrowOverride: Bool?
    private var foldsWhenNarrow: Bool { foldsWhenNarrowOverride ?? OmnibarNarrowFit.setting.value }
    lazy var badges = NSStackView(views: [focusModeBadgeView, machineBadgeView, egressButton, zoomButton, annotateButton, starButton])
    // Built on first use in init (no IUO).
    private lazy var fieldToEdge = field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OmnibarStyle.trailingPadding)
    private lazy var fieldToBadge = field.trailingAnchor.constraint(equalTo: badges.leadingAnchor, constant: -OmnibarStyle.fieldTrailingGap)
    let panel = OmniboxSuggestionPanel()
    /// The card stays over a close onto another blank tab until that tab's rows show (`BrowserChromeView.endOmnibarEditing(closingOnto:)`).
    let keptCard = OmnibarKeptCard()
    let density = DensityBinding()

    var reportedURL: URL?
    /// Whether the field's cursor rects were last built for editing.
    private var cursorRectsEditing = false
    /// The text area the bar's cursor rects were last built for.
    private var cursorTextArea = NSRect.zero
    /// The page's title, for a drag of the address out of the bar.
    public var pageTitle: (() -> String?)?
    /// The site icon of a suggestion row that names a site, the one already known for its site or
    /// fetched as the tab fetches favicons. `fetching` off answers only an icon already known for the site (an open
    /// tab's, the favicon cache's, the site's last good icon kept on disk) and never touches the network, as for the
    /// typed address, whose host may be half typed. Nil: kind glyphs.
    public var rowFavicon: ((_ url: URL, _ fetching: Bool, _ onUpdate: @escaping @MainActor (NSImage) -> Void) async -> NSImage?)? {
        get { panel.faviconSource }
        set { panel.faviconSource = newValue }
    }
    /// Enter loads typed text over https that may fall back to http
    /// (`HTTPSUpgradeFallback`); the chrome watches the load.
    public var onTypedHTTPSUpgrade: ((URL) -> Void)?
    /// The page's URL changed (the host refreshes the bookmark star).
    public var onPageURLChange: ((URL?) -> Void)?
    /// Bench marks (`debug.omnibar_bench`): the press path's stages, nil
    /// outside a bench run.
    public var benchProbe: ((String) -> Void)? {
        didSet {
            field.probe = benchProbe
            controller.probe = benchProbe
        }
    }
    /// Set by `focus()` for the responder change it causes.
    var pendingFocusSource: OmnibarInput.FocusSource?
    /// `beginSearch()` ran before the field had focus: the next focus starts the search.
    var pendingSearch = false
    var security: BrowserSecurityState = .none
    /// Built in init, where `onEffect` is set (no IUO; lazy because its closures capture self).
    private(set) lazy var controller = OmnibarController(
        field: field,
        popup: self,
        // Once the view is gone (a controller that outlives it): the engine's plain
        // resolver, as `suggest` answers `finished`.
        resolver: { [weak self, suggestionEngine] in self?.resolver ?? suggestionEngine.resolver },
        suggest: { [weak self] request in
            guard let self, !isReadOnly else { return OmniboxDelivery.finished }
            var request = request
            request.tabKey = tabKey
            request.allowsChromiumSchemes = allowsChromiumSchemes
            return suggestionEngine.deliveries(for: request)
        }
    )

    /// A bar that shows the page's address but never edits it: a system
    /// sign-in window (`WebAuthSessionWindow`), where navigating away would
    /// lose the sign-in. The same view, chip, URL styling, selection, copy
    /// and keys as an editable bar; typing, paste, Return, Paste and Go and
    /// suggestions do nothing. False for browser tabs and page popups.
    public var isReadOnly = false {
        didSet {
            field.isEditable = !isReadOnly
            field.isSelectable = true
            // The omnibar shows focus through its own capsule, never AppKit's ring.
            field.focusRingType = .none
        }
    }

    /// The text the bar shows now (the compact URL at rest, the full address
    /// or the typed text while editing).
    public var displayedText: String { field.currentText }

    /// Whether `key` reaches the state machine. A read-only bar keeps the
    /// keys that select or leave (Cmd-A, Cmd-L, Home, Escape).
    func admits(_ key: OmnibarInput.Key) -> Bool {
        guard isReadOnly else { return true }
        switch key {
        case .escape, .selectAll, .focusLocation, .home: return true
        default: return false
        }
    }

    /// Chromium tabs also load `chrome://` and `chrome-extension://` pages
    /// (Chromium's own WebUI and extension pages, which WebKit cannot show).
    public var allowsChromiumSchemes = false

    /// Extension omnibox keywords of the tab (`chrome.omnibox`), read on
    /// every reducer step (the tab caches them).
    public var keywordSource: () -> [OmnibarKeyword] = { [] }

    /// Suggestions of an extension keyword session, from the tab.
    public var keywordSuggest: (_ extensionID: String, _ text: String) async -> [BrowserSuggestion] {
        get { controller.keywordSuggest }
        set { controller.keywordSuggest = newValue }
    }

    /// Keyword session boundaries (`keywordStarted`, `keywordEnded`), for
    /// the tab's extension.
    public var onKeywordSession: ((OmnibarEffect) -> Void)?

    /// The tab this omnibar belongs to: never offered as its own Switch to Tab row.
    public var tabKey: String?

    var resolver: OmniboxResolver { resolver(includingExtensionKeywords: true) }

    func resolver(includingExtensionKeywords: Bool) -> OmniboxResolver {
        var resolver = suggestionEngine.resolver
        resolver.urlResolver.allowsChromiumSchemes = allowsChromiumSchemes
        // Extension keywords first (an extension's own keyword wins), then
        // the search engines' (Chrome's tab to search).
        let extensionKeywords = includingExtensionKeywords ? keywordSource() : []
        resolver.keywords = extensionKeywords + OmnibarKeyword.searchEngines(default: resolver.searchEngine)
        return resolver
    }

    public init(suggestionEngine: OmniboxSuggestionEngine = OmniboxSuggestionEngine()) {
        self.suggestionEngine = suggestionEngine
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        controller.resolverForInput = { [weak self, suggestionEngine] input in
            self?.resolver(includingExtensionKeywords: input.mayMatchExtensionKeyword) ?? suggestionEngine.resolver
        }
        controller.onEffect = { [weak self] effect in self?.perform(effect) }
        controller.onStep = { [weak self] in self?.updateChrome() }

        // The page drags out of the location icon while the field shows it.
        chip.dragItem = { [weak self] in
            guard let self, !controller.state.hasFocus, let url = controller.state.pageURL,
                  !BrowserNewTabPage.isNewTabPage(url) else { return nil }
            return BrowserURLDragItem(url: url, title: pageTitle?())
        }
        registerForDraggedTypes(Self.dropTypes)
        field.setPlaceholder(Strings.omnibarPlaceholder)
        field.delegate = self
        field.sink = self
        field.onFocus = { [weak self] in self?.fieldDidFocus() }
        field.onPasteAndGo = { [weak self] in self?.pasteAndGo() }
        field.pasteAndGoTitle = { [weak self] in self?.pasteAndGoTitle() }
        field.extraMenuItems = { [weak self] in self?.omnibarMenuItems() ?? [] }
        field.setAccessibilityLabel(Strings.omnibarPlaceholder)
        // A long URL truncates; it never widens the toolbar or the pane
        // (BrowserToolbarLayout decides the omnibar's width).
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // The chip is exactly its icon and label; the field takes the bar's spare width, so the
        // URL starts right after the chip, as in Chrome (https://github.com/manaflow-ai/cmux/issues/42273).
        // At the default 250 both views hugged alike and Auto Layout could widen the chip instead,
        // pushing the address to the right of its "Not secure" label. High, not required: the bar's
        // `chip.width >= chipSize` takes a new density's size before the chip's intrinsic width does.
        chip.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        for view in [backdrop, pill, chip, field] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        backdrop.isHidden = true
        addSubview(backdrop)
        addSubview(pill)
        addSubview(chip)
        addSubview(field)
        for view in [machineBadgeView, focusModeBadgeView, zoomButton, starButton, annotateButton, egressButton] as [NSView] { view.isHidden = true }
        badges.orientation = .horizontal
        badges.spacing = 4
        badges.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badges)
        let fieldCenter = field.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { [weak self] in OmnibarStyle.barHeight(scale: OmnibarStyle.scale(of: self)) },
            pill.leadingAnchor.constraint(equalTo: leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor),
            pill.topAnchor.constraint(equalTo: topAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor),

            density.bind(backdrop.leadingAnchor.constraint(equalTo: leadingAnchor)) { -OmnibarStyle.cardSideOutset },
            density.bind(backdrop.trailingAnchor.constraint(equalTo: trailingAnchor)) { OmnibarStyle.cardSideOutset },
            backdropTop,
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),

            density.bind(chip.leadingAnchor.constraint(equalTo: leadingAnchor)) { OmnibarStyle.chipLeading },
            density.bind(chip.centerYAnchor.constraint(equalTo: centerYAnchor)) { OmnibarStyle.chipCenterShift },
            density.bind(chip.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)) { OmnibarStyle.chipSize },
            density.bind(chip.heightAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.chipSize },

            density.bind(field.leadingAnchor.constraint(equalTo: chip.trailingAnchor)) {
                OmnibarStyle.textLeading
            },
            fieldToEdge,
            fieldCenter,
            // The star's plate sits as far from the bar's end as from its top, as Helium's does (2 pt at Compact).
            density.bind(badges.trailingAnchor.constraint(equalTo: trailingAnchor)) { -OmnibarStyle.badgesTrailingInset },
            badges.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        panel.onPick = { [weak self] row, disposition in self?.commitMarkedText(); self?.controller.send(.rowClick(row: row, disposition)) }
        panel.onHover = { [weak self] row, pointer in self?.controller.send(.rowHover(row: row, pointer: pointer)) }
        panel.onPreviewFavicon = { [weak self] in self?.chip.previewFavicon = $0 }
        keptCard.onDrop = { [weak self] in
            self?.panel.dismiss()
            self?.updateChrome()
        }
        density.update { [weak self] in
            guard let self else { return }
            field.font = OmnibarStyle.font
            field.setPlaceholder(Strings.omnibarPlaceholder)
            field.restyle(controller.state.fieldText, style: OmnibarPresentation(controller.state).style)
            // Measured after the font above: the field's own binding runs in its own loop, so a shift bound
            // beside the other constraints could read the font the density just replaced.
            fieldCenter.constant = OmnibarStyle.fieldBaselineShift(field: field)
            updateChrome()
        }
        density.start()
        pill.onHoverChange = { [weak self] hovering in self?.updateQuietIcons(fade: ChromeHover.fade(showing: hovering)) }
        pill.onLookChange = { [weak self] in self?.repaintInk() }
        followDisplay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Public

    /// True from focus until commit, cancel, or blur.
    public var isEditing: Bool { controller.state.hasFocus }

    /// The suggestion list is open (Ctrl-N/P/J/K move its selection).
    public var isShowingSuggestions: Bool { controller.state.isPopupOpen }

    var state: OmnibarState { controller.state }

    /// The machine whose localhost this tab sees, as a subtle chip; nil
    /// hides it (plans/cmux-next/remote-localhost.md section 6).
    public func setMachineBadge(_ text: String?, help: String?) {
        // Called on every render of the chrome; the same badge shows nothing new and moves no layout.
        if let shown = shownMachineBadge, shown.text == text, shown.help == help { return }
        shownMachineBadge = (text, help)
        if let text {
            machineBadgeView.show(text: text, help: help ?? text)
        }
        machineBadgeView.isHidden = text == nil
        updateBadgeSpace()
    }

    /// The machine badge last applied (`setMachineBadge`), so an unchanged one returns at once.
    private var shownMachineBadge: (text: String?, help: String?)?

    /// The machine chip's menu (the host's machine actions, cx-2cob).
    public var machineBadgeMenu: (() -> NSMenu?)? {
        get { machineBadgeView.makeMenu }
        set { machineBadgeView.makeMenu = newValue }
    }

    /// Browser focus mode's badge: nil hides it, else "Focus Mode" or, once
    /// the first Escape armed the exit, "Esc again to exit". It fades in and
    /// out (at once with fades off in the motion settings; Reduce Motion keeps a short fade).
    public func setFocusModeBadge(armed: Bool?) {
        if let armed { focusModeBadgeView.show(armed: armed); if focusModeBadgeWanted { updateBadgeSpace() } } // new words, width
        let shown = armed != nil
        guard focusModeBadgeWanted != shown else { return }
        focusModeBadgeWanted = shown; focusModeBadgeGeneration += 1
        let gen = focusModeBadgeGeneration
        // Fades off (motion switches; Reduce Motion keeps a short fade): apply at once (no zero-length animator proxy).
        guard Motion.feedback.animatesFades, Motion.canAnimate(in: focusModeBadgeView) else {
            focusModeBadgeView.layer?.removeAnimation(forKey: "opacity"); focusModeBadgeView.alphaValue = shown ? 1 : 0
            focusModeBadgeView.isHidden = !shown
            return updateBadgeSpace()
        }
        if !shown {
            Motion.feedback.animate(.fadeOut, in: focusModeBadgeView, { focusModeBadgeView.animator().alphaValue = 0 }) { [weak self] in
                // Shown again or superseded while fading out: stay visible for the active transition.
                guard let self, self.focusModeBadgeGeneration == gen, !self.focusModeBadgeWanted else { return }
                focusModeBadgeView.isHidden = true
                updateBadgeSpace()
            }
        } else {
            if focusModeBadgeView.isHidden { focusModeBadgeView.alphaValue = 0; focusModeBadgeView.isHidden = false }
            updateBadgeSpace()
            Motion.feedback.animate(.fadeIn, in: focusModeBadgeView) { focusModeBadgeView.animator().alphaValue = 1 }
        }
    }

    /// Whether the focus mode badge shows (or is fading in); tests, diagnostics.
    public var showsFocusModeBadge: Bool { focusModeBadgeWanted }
    /// The focus mode badge's text (tests, diagnostics).
    public var focusModeBadgeText: String? { showsFocusModeBadge ? focusModeBadgeView.shownText : nil }

    func updateBadgeSpace() {
        let wanted = !machineBadgeView.isHidden || !starButton.isHidden || !focusModeBadgeView.isHidden
            || !zoomButton.isHidden || !annotateButton.isHidden || !egressButton.isHidden
        applyNarrowFit()
        let visible = wanted && !badges.isHidden
        guard fieldToBadge.isActive != visible else { return }
        fieldToEdge.isActive = !visible
        fieldToBadge.isActive = visible
    }

    /// A narrow bar folds the chip's label, then hides the badges, before the text runs under them (OmnibarNarrowFit),
    /// while ``OmnibarNarrowFit/setting`` is on. Off (the default) nothing folds and nothing is measured.
    private func applyNarrowFit() {
        guard foldsWhenNarrow else {
            badgeWidths = nil
            chip.collapsesLabel = false
            if badges.isHidden { badges.isHidden = false }
            return
        }
        benchProbe?("badges.measure") // the chip's label and each badge measured (tests count it)
        let shown = badges.arrangedSubviews.filter { !$0.isHidden }
        let badgesWidth = shown.isEmpty ? 0 : shown.reduce(0) { $0 + $1.fittingSize.width } + shown.dropLast().reduce(0) { $0 + AnnotatePageButton.spacing(after: $1, in: badges) }
        let widths = OmnibarNarrowFit.Widths(chipLeading: OmnibarStyle.chipLeading, chipIcon: OmnibarStyle.chipSize, chipLabeled: chip.labeledWidth,
                                             textLeading: OmnibarStyle.textLeading, badges: badgesWidth, badgesInset: OmnibarStyle.badgesTrailingInset,
                                             fieldTrailingGap: OmnibarStyle.fieldTrailingGap, trailingPadding: OmnibarStyle.trailingPadding)
        badgeWidths = widths
        let fit = widths.fit(at: bounds.width)
        chip.collapsesLabel = !fit.showsChipLabel
        if badges.isHidden == fit.showsBadges { badges.isHidden = !fit.showsBadges }
    }

    /// Shows the page's URL again after a commit that loaded nothing in
    /// this tab (`chrome://settings` opened Settings instead).
    public func showPageURL() { controller.send(.pageURLChanged(reportedURL)) }

    /// Shows the page's URL. While editing, typed text never changes.
    public func update(url: URL?, security: BrowserSecurityState) {
        if url != reportedURL {
            reportedURL = url
            controller.send(.pageURLChanged(url))
            onPageURLChange?(url)
        }
        if security != self.security {
            self.security = security
            updateChrome()
        }
    }

    /// The focus coordinator's way in (Cmd-L, a new browser tab): focuses
    /// the field with the full URL selected (Chromium `SetFocus(true)`).
    /// Focusing again while focused selects everything again. This is the
    /// only place the omnibar moves the first responder, and only on the
    /// coordinator's behalf (`FocusEffectApplier`).
    public func focus() {
        guard field.currentEditor() == nil else {
            controller.send(controller.state.hasFocus ? .key(.focusLocation) : .focusGained(.keyboard))
            return
        }
        pendingFocusSource = .keyboard
        defer { pendingFocusSource = nil }
        window?.makeFirstResponder(field)
    }

    /// The focus coordinator's return to a tab left from its address bar
    /// (Chromium `OmniboxViewViews::OnTabChanged`): focuses the field with
    /// the selection it had when focus left, not all selected.
    public func restoreFocus() {
        guard field.currentEditor() == nil else { return }
        pendingFocusSource = .programmatic
        defer { pendingFocusSource = nil }
        window?.makeFirstResponder(field)
    }

    /// Opt-Cmd-F (Chrome's Search the Web): a search with the default
    /// engine in the focused field ("Search Google" in the chip, empty text).
    /// Called after the focus coordinator focused the field; a focus that
    /// lands later (a Chromium page window giving key back) starts it then.
    public func beginSearch() {
        guard controller.state.hasFocus else {
            pendingSearch = true
            return
        }
        controller.send(.key(.searchWithDefaultEngine))
    }

    /// Return with a disposition while the field is editing (the
    /// `omnibar.openIn…Tab` actions, Cmd-Return): commits the highlighted
    /// row or the typed text to `disposition`, as the field's own Return
    /// does. Returns false when the field is not editing.
    @discardableResult
    public func commit(_ disposition: OmnibarDisposition) -> Bool {
        guard admits(.enter(disposition)) else { return false }
        return controller.send(.key(.enter(disposition)))
    }

    /// Verification hook (`BrowserDebugWindow`, tests): focuses the field
    /// and types `text` one character at a time through the field editor,
    /// as keystrokes do.
    func debugType(_ text: String) {
        focus()
        for character in text {
            guard let editor = field.currentEditor() as? NSTextView else { return }
            editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    /// Verification hook (`debug.omnibar_type`): types `text` as `debugType`
    /// does, then (with `commit`) gives the field editor a Return key-down,
    /// so the commit takes the path a real Return takes once the key reaches
    /// the field (`OmnibarFieldEditor.keyDown`, then the omnibar reducer).
    /// The window need not be key. Returns false when the field did not
    /// start editing.
    @discardableResult
    public func debugTypeAndCommit(_ text: String, commit: Bool = true) -> Bool {
        debugType(text)
        guard let editor = field.currentEditor() as? NSTextView else { return false }
        guard commit else { return true }
        guard let enter = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ) else { return false }
        editor.keyDown(with: enter)
        return true
    }

    var fieldEditor: OmnibarFieldEditor? { field.editor }

    // MARK: Events in

    private func fieldDidFocus() {
        controller.send(.focusGained(pendingFocusSource ?? (isMouseDownInField(NSApp.currentEvent) ? .mouse : .programmatic)))
        if pendingSearch {
            pendingSearch = false
            controller.send(.key(.searchWithDefaultEngine))
        }
    }

    /// A press in the bar focused it (not a click elsewhere, such as a
    /// new-tab button, that moved focus here). The bar around the text
    /// forwards its presses to the field (`mouseDown(with:)`).
    private func isMouseDownInField(_ event: NSEvent?) -> Bool {
        guard let event, [.leftMouseDown, .rightMouseDown].contains(event.type), event.window === window else { return false }
        return bounds.contains(convert(event.locationInWindow, from: nil))
    }

    /// Reports what the field editor holds now. The applier's own writes
    /// are echoes and are dropped.
    func observeField(kind: OmnibarState.EditKind?) {
        guard !controller.isApplying, let editor = field.currentEditor() as? NSTextView else { return }
        let marked = editor.hasMarkedText() ? editor.markedRange() : nil
        controller.send(.fieldChanged(.init(text: editor.string, selection: editor.selectedRange(), marked: marked), kind))
    }

    /// A click on a row or Paste and Go ends an IME composition first, as a
    /// click elsewhere does; the commit reaches the state machine as an edit.
    func commitMarkedText() {
        guard let editor = field.editor, editor.hasMarkedText() else { return }
        editor.unmarkText()
        editor.inputContext?.discardMarkedText()
    }

    // MARK: Effects out

    private func perform(_ effect: OmnibarEffect) {
        switch effect {
        case .began:
            benchProbe?("began")
            onEvent?(.didBeginEditing)
            benchProbe?("began.done")
        case .ended(let reason): onEvent?(.didEndEditing(reason))
        case .openedInBackground(let url): onEvent?(.didOpenInBackground(url))
        case .keywordOpenedInBackground(let id, let text): onEvent?(.didEnterKeywordInBackground(extensionID: id, text: text))
        case .beep: NSSound.beep()
        case .deleteSuggestion(let url): suggestionEngine.deleteSuggestion(url)
        case .typedNavigation(let url): suggestionEngine.noteTyped(url)
        case .hostTypoFixed(let host): suggestionEngine.resolver.hostTypoMemory.recordFix(of: host)
        case .typedHTTPSUpgrade(let url): onTypedHTTPSUpgrade?(url)
        case .copyAnswer(let answer):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(answer, forType: .string)
        case .keywordStarted, .keywordEnded: onKeywordSession?(effect)
        case .query, .cancelQuery, .keywordInput: break
        }
    }

    // MARK: The bar around the text

    /// One rectangle, in bar coordinates, for the I-beam and for the press
    /// that focuses the field (`OmnibarPointer`): from the page-info chip to
    /// the first shown trailing badge (or the bar's end), the bar's full
    /// height. The chip, badges and star keep the arrow and their presses.
    var textArea: NSRect {
        let leading = chip.isHidden ? bounds.minX : chip.frame.maxX
        let trailing = !badges.isHidden && badges.arrangedSubviews.contains { !$0.isHidden } ? badges.frame.minX : bounds.maxX
        return NSRect(x: leading, y: bounds.minY, width: max(0, trailing - leading), height: bounds.height)
    }

    /// A press in the text area around the text (above and below the line,
    /// past its end) is a press in the field, as in every browser: the first
    /// one focuses and selects the whole address, a later one places the
    /// caret at the nearest character.
    public override func mouseDown(with event: NSEvent) {
        guard isBarHit(event) else { return super.mouseDown(with: event) }
        benchProbe?("bar.mouseDown")
        // While editing the field editor tracks the press (it reports it to
        // the state machine itself).
        if controller.state.hasFocus, let editor = field.editor { return editor.mouseDown(with: event) }
        // At rest the bar focuses the field itself, as the first click on the
        // text does: forwarding a press outside the field's frame to
        // NSTextField left focus and selection to AppKit's text tracking,
        // which sometimes ended with a caret and no select-all (nxdog96 N4).
        controller.send(.fieldMouseDown(clickCount: event.clickCount, button: .left, word: nil))
        if let editor = field.editor, window?.firstResponder === editor {
            // The field still edits (the state machine had let go): focus it
            // in place, as `focus()` does, without an end-editing round trip.
            controller.send(.focusGained(.mouse))
        } else {
            pendingFocusSource = .mouse
            window?.makeFirstResponder(field)
            pendingFocusSource = nil
        }
        controller.send(.fieldMouseUp)
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard isBarHit(event) else { return super.rightMouseDown(with: event) }
        field.rightMouseDown(with: event)
    }

    /// The press landed on the bar itself inside the text area, not on a
    /// chip, badge or star that passed it up the responder chain.
    private func isBarHit(_ event: NSEvent) -> Bool {
        guard let superview, hitTest(superview.convert(event.locationInWindow, from: nil)) === self else { return false }
        return textArea.contains(convert(event.locationInWindow, from: nil))
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        field.acceptsFirstMouse(for: event)
    }

    /// The I-beam over the text area, the arrow beside the chip and the
    /// badges (`OmnibarPointer`); the rects follow the text area.
    public override func resetCursorRects() {
        // In a layout screen the toolbar row's rule gives the same cursors from the screen's one area (`ArrowCursorView`).
        guard !isServedByPanePointerArea else { return }
        let text = textArea
        cursorTextArea = text
        addCursorRect(text, cursor: OmnibarPointer.cursor(.bar).cursor)
        let edge = OmnibarPointer.cursor(.barEdge).cursor
        if text.minX > bounds.minX { addCursorRect(NSRect(x: bounds.minX, y: bounds.minY, width: text.minX - bounds.minX, height: bounds.height), cursor: edge) }
        if text.maxX < bounds.maxX { addCursorRect(NSRect(x: text.maxX, y: bounds.minY, width: bounds.maxX - text.maxX, height: bounds.height), cursor: edge) }
    }

    /// With the fold on, a new width can fold or unfold the chip's label and the badges: measured again only when it
    /// crosses a fold of the last measure (``OmnibarNarrowFit/Widths``). The bar's width comes from the toolbar, never
    /// from what folds here. Off, a new width changes nothing here.
    public override func setFrameSize(_ newSize: NSSize) {
        let old = frame.width
        super.setFrameSize(newSize)
        guard newSize.width != old, foldsWhenNarrow else { return }
        if badgeWidths.map({ $0.fit(at: old) != $0.fit(at: newSize.width) }) ?? true { updateBadgeSpace() }
    }

    public override func layout() {
        // Before the pass, so the card top's frame takes this reach in the same pass, not the next one.
        updateBackdropReach()
        super.layout()
        if textArea != cursorTextArea, !isServedByPanePointerArea { window?.invalidateCursorRects(for: self) }
    }

    /// Keeps the card top's reach on the tab pills above the bar as the bar moves (a resize, a split, a density).
    private func updateBackdropReach() {
        let reach = -OmnibarStyle.cardTopOutset(bar: self)
        if backdropTop.constant != reach { backdropTop.constant = reach }
    }

    // MARK: Appearance

    private func updateChrome() {
        benchProbe?("chrome.update")
        let state = controller.state
        if state.hasFocus != cursorRectsEditing {
            // The field's cursor follows editing (`AddressField.resetCursorRects`).
            cursorRectsEditing = state.hasFocus
            if !isServedByPanePointerArea { window?.invalidateCursorRects(for: field) }
        }
        // A card kept over its tab's close (`OmnibarKeptCard`) keeps the bar's card look until its rows show or it goes.
        if keptCard.isKept { keptCard.note(focused: state.hasFocus, asked: controller.pendingQuery != nil, blank: state.retainedText == nil && state.permanentText.isEmpty) }
        let cardOpen = state.isPopupOpen || (keptCard.isKept && panel.isVisible)
        pill.state = cardOpen ? .card : (state.hasFocus ? .editing : .idle)
        // The bar's card top appears immediately in the rounded shell, or fades in with Helium's card otherwise.
        if cardOpen, backdrop.isHidden {
            if OmnibarStyle.drawsUnifiedCardBorder || state.popup.replacesTypedRows {
                backdrop.alphaValue = 1
                backdrop.isHidden = false
            } else {
                backdrop.alphaValue = 0
                backdrop.isHidden = false
                Motion.overlays.animate(.omniboxPopup, in: backdrop) { backdrop.animator().alphaValue = 1 }
            }
        } else if !cardOpen, !backdrop.isHidden {
            backdrop.isHidden = true
        }
        if cardOpen {
            backdrop.opensUpward = toolbarOpensUpward
            updateBackdropReach()
        }
        let site = PageInfoSite(url: state.pageURL, security: security)
        chip.indicator = PageInfoIndicator.resolve(site: site, chip: OmnibarPresentation(state).chip)
        updateStarVisibility()
        updateBadgeSpace() // a new label (Not secure, a keyword) may not fit the bar's width
        updateQuietIcons(fade: nil)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            keptCard.end()
            panel.dismiss()
        }
    }

    /// The bar was sized before it had a window, at the main screen's scale: its height snaps to this window's pixels.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { density.reapply() }
    }

    /// A move to a screen with another scale snaps the bar's height again (Spacious's 37.5 pt: 38 at 1x, 37.5 at 2x).
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        density.reapply()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        repaintInk()
        updateChrome()
    }

    /// Every mark on the bar takes the bar's ink again (`OmnibarStyle.ink`): the look changed (glass, transparent,
    /// flat, its tint or coverage), which brings no appearance change and no theme repaint.
    func repaintInk() {
        field.repaintInk()
        chip.repaintInk()
        for view in [starButton, zoomButton, annotateButton, egressButton, machineBadgeView] as [NSView] { view.needsDisplay = true }
    }
}
