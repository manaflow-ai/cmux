public import AppKit
public import CmuxNextDesign
import Observation

/// The New Tab page's omnibar row: a browser tab's own chrome (``BrowserChromeView``, one implementation with every
/// browser tab: layout, density, glass, buttons, field, suggestions and keys), so the bar on a New Tab page is a browser
/// tab's bar to the pixel. It shows muted Back, Forward and Reload (disabled because the page has no history) so
/// switching between a New Tab page and a browser tab keeps the field stationary, bound to a ``NewTabPageTab`` that
/// stands for the page: an empty address, no history, and a commit becomes the page's browser pick. The App puts it over
/// the page and gives it what it needs of the app (``Actions``).
@MainActor
public final class NewTabOmnibarRow: NSView, ToolbarEdgeHosting {
    /// What the row asks of the app.
    public struct Actions {
        /// A commit in the bar: `url` opens with `disposition` (`.currentTab` replaces the New Tab page,
        /// `.newBackgroundTab` opens a background tab and keeps the page, `.newForegroundTab` opens a new
        /// foreground tab, `.newWindow` opens a new window).
        public var open: @MainActor (_ url: URL, _ disposition: OmnibarDisposition) -> Void
        /// The bar gives the keyboard back to the page (a commit, Escape).
        public var focusPage: @MainActor () -> Void
        /// A toolbar button that opens one of the page's menus (Browser Profile, More), under `anchor`.
        public var press: @MainActor (_ button: BrowserToolbarButton, _ anchor: NSView) -> Void
        /// The default profile's extensions; nil while Chromium is not running.
        public var extensions: @MainActor () -> BrowserExtensionStore?

        public init(open: @escaping @MainActor (URL, OmnibarDisposition) -> Void, focusPage: @escaping @MainActor () -> Void,
                    press: @escaping @MainActor (BrowserToolbarButton, NSView) -> Void,
                    extensions: @escaping @MainActor () -> BrowserExtensionStore?) {
            (self.open, self.focusPage, self.press, self.extensions) = (open, focusPage, press, extensions)
        }
    }

    public let chrome: BrowserChromeView
    /// The page's toolbar state, as a browser tab's (`BrowserEntry`): the app sets its hooks (the toolbar's pins, the
    /// profile badge).
    public let entry: BrowserEntry
    private let page: NewTabPageTab
    private let actions: Actions

    /// - Parameters:
    ///   - key: the New Tab page's tab (``key``).
    ///   - cardClip: the view the suggestion card opens over (the page, as under a browser tab's bar).
    ///   - suggestions: the suggestion engine of the page's profile; `history`: its history.
    public convenience init(key: String, cardClip: NSView, suggestions: (any BrowserTab) -> OmniboxSuggestionEngine,
                            history: (any BrowserHistoryStore)?, actions: Actions) {
        self.init(key: key, cardClip: cardClip, suggestions: suggestions, history: history, actions: actions, isPaneField: false)
    }

    private init(key: String, cardClip: NSView, suggestions: (any BrowserTab) -> OmniboxSuggestionEngine,
                 history: (any BrowserHistoryStore)?, actions: Actions, isPaneField: Bool) {
        self.actions = actions
        page = NewTabPageTab(id: BrowserTabID(rawValue: key), extensions: actions.extensions())
        let engine = suggestions(page)
        entry = BrowserEntry(tab: page, suggestionEngine: engine, history: history)
        chrome = BrowserChromeView(tab: page, suggestionEngine: engine, navigation: !isPaneField)
        super.init(frame: .zero)
        chrome.handlesDefaultShortcuts = false // shortcuts route through the action registry, as in a browser pane
        chrome.hosted.rowField.isNewTabRow = !isPaneField
        chrome.cardClip = cardClip
        chrome.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chrome)
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: trailingAnchor),
            chrome.topAnchor.constraint(equalTo: topAnchor),
            chrome.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let state = entry.state
        state.tabKey = key
        page.onNavigate = { url in actions.open(url, .currentTab) }
        page.onFocus = { actions.focusPage() }
        // Cmd-Return, Option-Shift-Return, Option-Return, Cmd-Shift-Return, Shift-Return, modified row clicks:
        // preserve the exact disposition so background/foreground/new-window opens keep the page intact.
        state.onOpenURL = { url, disposition in actions.open(url, disposition) }
        state.onToolbarPress = { [weak self] button in self?.press(button) }
        chrome.bind(page, state: state)
        if !isPaneField {
            // Paint muted New Tab inks and transparent rest pill immediately after `isNewTabRow` is set.
            for button in [chrome.backButton, chrome.forwardButton, chrome.reloadButton] { button.updateFill() }
            chrome.addressBar.repaintInk()
            chrome.addressBar.pill.refresh(animated: false)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The New Tab page's tab now: a spare page moves to the tab that adopts it.
    public var key: String {
        get { entry.state.tabKey ?? page.id.rawValue }
        set { entry.state.tabKey = newValue }
    }
    /// The machine of the pane that shows the page: the app finds the page by its tab and machine.
    public var machine: String?

    /// A page made before Chromium ran (restored at launch) has no extension store yet: once Chromium runs, the row
    /// takes the store and the Extensions button shows, as on a browser tab's bar. Call it when the page shows.
    public func findExtensions() {
        guard !page.hasExtensions, let store = actions.extensions() else { return }
        page.extensions = store
        chrome.refreshExtensionHost()
    }

    /// Focus Location Bar (Cmd-L): the field takes the keyboard, its text selected, as on a browser tab's row.
    public func focusLocation() {
        chrome.addressBar.focus()
    }

    /// Ends any active edit, dismisses the suggestion card, and returns the exact resting state for the leaving tab.
    @discardableResult
    public func saveAndEndEditingForTabSwitch(resignKeyboard: Bool = true) -> OmnibarState {
        chrome.addressBar.endEditingForTabSwitch(resignKeyboard: resignKeyboard)
    }

    /// Restores a tab's saved resting omnibar state (and hidden toggle) into this row.
    public func restoreOmnibarState(_ state: OmnibarState, isOmnibarHidden: Bool = false) {
        chrome.addressBar.restore(state)
        if chrome.isOmnibarHidden != isOmnibarHidden {
            chrome.isOmnibarHidden = isOmnibarHidden
            chrome.setToolbarHidden(chrome.wantsToolbarHidden)
        }
    }

    /// Wipes all tab-specific omnibar state so a recycled or reused row never leaks another tab's text or popup.
    public func resetOmnibarState(resignKeyboard: Bool = true) {
        let bar = chrome.addressBar
        chrome.extensionToolbar.hidePopups()
        chrome.pageInfoIfMade?.close()
        let barClean = !bar.isEditing && bar.field.currentEditor() == nil && bar.controller.isCleanEmptyIdle
            && !bar.pendingSearch && bar.security == .none && bar.reportedURL == nil
        if !barClean {
            _ = bar.endEditingForTabSwitch(resignKeyboard: resignKeyboard)
            bar.restore(OmnibarState())
        }
        chrome.wakingAddress = nil
        if chrome.isOmnibarHidden {
            chrome.isOmnibarHidden = false
            chrome.setToolbarHidden(chrome.wantsToolbarHidden)
        }
    }

    /// Pixel-grid height of the New Tab omnibar row (`BrowserChromeView.currentToolbarHeight`) for `scale`.
    public static func toolbarRowHeight(scale: CGFloat) -> CGFloat {
        OmnibarStyle.toolbarHeight(scale: scale)
    }

    private func press(_ button: BrowserToolbarButton) {
        guard button == .profile || button == .overflow, let anchor = chrome.toolbarButtons.popupAnchor(for: button) else { return }
        actions.press(button, anchor)
    }

    // MARK: ToolbarEdgeHosting (the row stays on top: the page under it lays out from the top)

    public var toolbarPosition: ToolbarPosition {
        get { .top }
        set {} // swiftlint:disable:this unused_setter_value
    }
    public var showsToolbarRow: Bool { chrome.showsToolbarRow }
    public var meetsTabStrip: Bool {
        get { chrome.meetsTabStrip }
        set { chrome.meetsTabStrip = newValue }
    }
}

/// The row's field in the pane's tab row (``OmnibarPlacement``): the row's chrome answers.
extension NewTabOmnibarRow: PaneTabRowFieldHosting {
    public func takeTabRowField(_ offer: PaneTabRowFieldOffer?, from pane: AnyObject) -> PaneTabRowFieldTake? { chrome.hosted.rowField.takeTabRowField(offer, from: pane) }
    public var onTabRowFieldChange: (() -> Void)? {
        get { chrome.hosted.rowField.onTabRowFieldChange }
        set { chrome.hosted.rowField.onTabRowFieldChange = newValue }
    }

    /// A pane's own field row (``OmnibarPlacement/compact``): a tab with no address field of its own (a terminal, a
    /// chat) shows this one at the start of the tab row, with no toolbar buttons. `open`: a committed address;
    /// `focusPage`: the keyboard goes back to the pane's content. The address opens in another tab and no page ever
    /// reports to this field, so after a commit the field shows no address again (``AddressBarView/showPageURL()``):
    /// the address stayed as the field's page, with a site's chip.
    public static func paneField(key: String, cardClip: NSView, suggestions: (any BrowserTab) -> OmniboxSuggestionEngine,
                                 history: (any BrowserHistoryStore)?, open: @escaping @MainActor (URL, OmnibarDisposition) -> Void,
                                 focusPage: @escaping @MainActor () -> Void) -> NewTabOmnibarRow {
        weak var made: NewTabOmnibarRow?
        let actions = Actions(open: { url, disposition in
            if disposition != .newBackgroundTab { made?.chrome.addressBar.showPageURL() }
            open(url, disposition)
        }, focusPage: focusPage, press: { _, _ in }, extensions: { nil })
        let row = NewTabOmnibarRow(key: key, cardClip: cardClip, suggestions: suggestions, history: history, actions: actions, isPaneField: true)
        made = row
        row.chrome.hosted.rowField.showFieldOnly()
        return row
    }
}

/// The New Tab page as a browser tab to its row (``NewTabOmnibarRow``): no engine and no page of its own (the page
/// draws under the row), an empty address, and a load that becomes the page's browser pick (`onNavigate`).
@MainActor
@Observable
final class NewTabPageTab: BrowserTab {
    let id: BrowserTabID
    let engineKind: BrowserEngineKind = .webkit
    let profileID: BrowserProfileID = .default
    let presentation: BrowserPresentation = .inView
    private(set) var state: BrowserTabState
    let favicon: NSImage? = nil
    let pendingPrompts: [BrowserPrompt] = []
    @ObservationIgnored weak var delegate: (any BrowserTabDelegate)?
    @ObservationIgnored weak var keyRouter: (any BrowserKeyRouting)?
    @ObservationIgnored let contentView = NSView()
    @ObservationIgnored var onNavigate: ((URL) -> Void)?
    /// The row gives the keyboard back to the page (a commit, Escape).
    @ObservationIgnored var onFocus: (() -> Void)?

    /// The default profile's extensions (the Extensions button, as on a browser tab's row); nil while Chromium is not
    /// running, and the row then shows no Extensions button.
    @ObservationIgnored var extensions: BrowserExtensionStore?
    var hasExtensions: Bool { extensions != nil }
    @ObservationIgnored var extensionActionAnchor: ((String) -> CGRect?)?
    /// The protocol's store while Chromium is off, never shown (``showsExtensionToolbar`` is false): made on first ask.
    @ObservationIgnored private var noExtensions: BrowserExtensionStore?

    init(id: BrowserTabID, extensions: BrowserExtensionStore?) {
        self.id = id
        self.extensions = extensions
        var state = BrowserTabState(url: nil, title: nil)
        state.phase = .finished
        self.state = state
    }

    func load(_ url: URL) { onNavigate?(url) }
    func reload() {}
    func goBack() {}
    func goForward() {}
    func stop() {}

    func setFocused(_ focused: Bool) {
        if focused { onFocus?() }
    }

    func setContentVisible(_ visible: Bool) {}

    func snapshot() async throws -> CGImage { throw BrowserTabError.snapshotUnavailable }
    func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue { throw BrowserTabError.closed }
    func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult { .none }
    func clearFind() {}
    func setZoom(_ zoom: Double) {}
    func exitContentFullscreen() {}
    func showDevTools() {}
    func close() {}
}

/// `chrome://version` typed in the New Tab page's bar opens Chromium's page in a Chromium tab, not a search:
/// the page has no engine, and its commit opens a new tab on the engine the address needs.
extension NewTabPageTab: BrowserChromiumPageOpening {}

/// The Extensions button on the New Tab page's row, as on a browser tab's (Chrome shows it on its New Tab page too): the
/// menu lists the default profile's extensions. The page runs no extension action (no page to act on).
extension NewTabPageTab: BrowserExtensionActionHosting {
    var extensionActions: [CEFExtensionAction] { [] }
    var openExtensionPopup: String? { nil }
    var showsExtensionToolbar: Bool { extensions != nil }
    var extensionStore: BrowserExtensionStore {
        if let extensions { return extensions }
        if let noExtensions { return noExtensions }
        let store = BrowserExtensionStore(profile: .default, backend: NoExtensionBackend())
        noExtensions = store
        return store
    }
    func runExtensionAction(_ id: String, anchor: CGRect) {}
    func hideExtensionPopups() {}
    func showExtensionActionMenu(_ id: String, atScreenPoint point: CGPoint) {}
}

/// No extensions: the store behind a New Tab row while Chromium is not running.
@MainActor
private final class NoExtensionBackend: BrowserExtensionBackend {
    var supportsManagement: Bool { false }
    func snapshot() -> (extensions: [BrowserExtensionInfo], commands: [BrowserExtensionCommand])? { nil }
    func setEnabled(_ id: String, _ enabled: Bool) -> Bool { false }
    func uninstall(_ id: String) -> Bool { false }
    func reload(_ id: String) -> Bool { false }
    func setPinned(_ id: String, _ pinned: Bool) -> Bool { false }
    func openOptions(_ id: String, from tab: (any BrowserTab)?) -> Bool { false }
    func loadUnpacked(at path: String) -> Bool { false }
    func runCommand(_ command: BrowserExtensionCommand, in tab: any BrowserTab) -> Bool { false }
}
