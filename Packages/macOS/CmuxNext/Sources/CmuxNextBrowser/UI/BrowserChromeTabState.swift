public import AppKit
public import CmuxNextCompat
import CmuxNextDesign

/// What one browser tab shows in its pane's chrome, kept with the tab while another tab of the pane shows
/// (Chrome's model: one `BrowserView` and `ToolbarView` per window, and per tab only the state the toolbar
/// shows for it, `OmniboxView::SaveStateToTab`, `FindBarController::ChangeWebContents`). The pane's chrome
/// binds to the selected tab's state (`BrowserChromeView.bind(_:state:)`); a new tab in a pane that has a
/// chrome builds no chrome view.
///
/// The host writes a tab's hooks and per-tab presentation here, never on a chrome it does not show: each write
/// reaches the chrome while it shows this tab (`chrome`), and the chrome takes all of them when it binds the tab.
@MainActor
public final class BrowserChromeTabState: BrowserPageCommitObserving, Sendable {
    /// The chrome showing this tab now; nil while the tab does not show (its pane shows another tab, or none).
    public internal(set) weak var chrome: BrowserChromeView?
    /// Design mode and the forced color scheme (the toolbar's buttons read them).
    public let modes = BrowserPageModes()

    // MARK: The chrome's per-tab hooks (`BrowserChromeView`'s properties of the same names)

    /// The tab's loads, followed while it lives, shown or not (`BrowserPageLoads`); history and finished pages go here.
    let loads = BrowserPageLoads()
    public var onPageFinished: ((URL) -> Void)? {
        get { loads.onPageFinished }
        set { loads.onPageFinished = newValue }
    }
    /// Each main-frame URL the tab commits, once (`BrowserPageLoads.onPageCommitted`).
    public var onPageCommitted: ((URL) -> Void)? {
        get { loads.onPageCommitted }
        set { loads.onPageCommitted = newValue }
    }
    /// Each new document the tab commits, with its URL and whether it replaced another page (`BrowserPageLoads.onNewDocument`).
    public var onNewDocument: ((_ url: URL, _ replaces: Bool) -> Void)? {
        get { loads.onNewDocument }
        set { loads.onNewDocument = newValue }
    }
    public var loadOverride: ((URL) -> Bool)? { didSet { chrome?.loadOverride = loadOverride } }
    public var onOpenURL: ((URL, OmnibarDisposition) -> Void)? { didSet { chrome?.onOpenURL = onOpenURL } }
    public var onTypedCommit: (() -> Void)? { didSet { chrome?.onTypedCommit = onTypedCommit } }
    public var onReturnFocusToPage: (() -> Void)? { didSet { chrome?.onReturnFocusToPage = onReturnFocusToPage } }
    public var onContentFullscreenChange: ((Bool) -> Void)? { didSet { chrome?.onContentFullscreenChange = onContentFullscreenChange } }
    public var machineBadge: ((URL?) -> (text: String, help: String)?)? { didSet { chrome?.machineBadge = machineBadge } }
    public var certificateWarningRouter: ((CertificateWarningCommand) -> Bool)? {
        didSet { chrome?.certificateWarningRouter = certificateWarningRouter }
    }
    public var pageInfoCommandRouter: ((PageInfoCommand) -> Bool)? { didSet { chrome?.pageInfoCommandRouter = pageInfoCommandRouter } }
    public var extensionMenuHandler: (any ExtensionMenuHandling)? { didSet { chrome?.extensionMenuHandler = extensionMenuHandler } }
    public var onFocusModeBadgePress: (() -> Void)? { didSet { chrome?.onFocusModeBadgePress = onFocusModeBadgePress } }
    public var history: (any BrowserHistoryStore)? {
        get { loads.history }
        set { loads.history = newValue }
    }

    // MARK: The omnibar's per-tab parts

    public var suggestionEngine: OmniboxSuggestionEngine? {
        didSet { if let suggestionEngine { chrome?.addressBar.suggestionEngine = suggestionEngine } }
    }
    public var tabKey: String? { didSet { chrome?.addressBar.tabKey = tabKey } }
    /// The tab's browser profile as the toolbar's profile button draws it (nil: its plain glyph, an incognito tab).
    public var profileBadge: BrowserProfileBadge? { didSet { chrome?.toolbarButtons.profileBadge = profileBadge } }
    public var machineBadgeMenu: (() -> NSMenu?)? { didSet { chrome?.addressBar.machineBadgeMenu = machineBadgeMenu } }
    /// A Cloud browser tab's egress switch for the page at a URL (https://github.com/manaflow-ai/cmux/issues/76303);
    /// nil, or nil returned, hides it.
    public var egressSwitch: ((URL?) -> BrowserEgressSwitch?)? { didSet { chrome?.updateMachineBadge() } }
    /// A choice made with the egress switch.
    public var onEgressChoice: ((BrowserEgressSwitch.Choice) -> Void)? { didSet { chrome?.addressBar.onEgressChoice = onEgressChoice } }
    /// Reads the egress switch again (its machine's choice changed).
    public func refreshEgressSwitch() { chrome?.updateMachineBadge() }
    public var bookmarkStar: BookmarkStarState = .hidden { didSet { chrome?.addressBar.setBookmarkStar(bookmarkStar) } }
    public var onBookmarkStar: ((NSView) -> Void)? { didSet { chrome?.addressBar.onBookmarkStar = onBookmarkStar } }
    public var onPageURLChange: ((URL?) -> Void)? { didSet { chrome?.addressBar.onPageURLChange = onPageURLChange } }
    public var rowFavicon: ((_ url: URL, _ fetching: Bool, _ onUpdate: @escaping @MainActor (NSImage) -> Void) async -> NSImage?)? { didSet { chrome?.addressBar.rowFavicon = rowFavicon } }

    // MARK: The toolbar's per-tab parts

    public var profileName: String? { didSet { chrome?.toolbarButtons.profileName = profileName } }
    public var onToolbarPress: ((BrowserToolbarButton) -> Void)? { didSet { chrome?.toolbarButtons.onPress = onToolbarPress } }
    /// The toolbar's other per-tab sources (shortcut hints, the tab's downloads, media, pins), set on each bind.
    public var configureToolbar: ((BrowserToolbarButtonsView) -> Void)? {
        didSet {
            guard let buttons = chrome?.toolbarButtons else { return }
            buttons.batchSources { configureToolbar?(buttons) }
        }
    }

    // MARK: Per-tab presentation

    public var showsFocusModeIndicator = false { didSet { chrome?.showsFocusModeIndicator = showsFocusModeIndicator } }
    public var focusModeExitArmed = false { didSet { chrome?.focusModeExitArmed = focusModeExitArmed } }
    /// The bar under the toolbar (the bookmarks bar) and its height.
    public var accessory: (view: NSView, height: CGFloat)? {
        didSet { chrome?.setAccessoryView(accessory?.view, height: accessory?.height ?? 0) }
    }
    /// The tab's notice, from ``showNotice(_:action:untilResolved:)`` until the person closes it
    /// (`BrowserChromeView.closeNotice`), its time ends (one not `untilResolved`), or its condition ends
    /// (``hideNotice(saying:)``). The tab holds it, shown or not: every chrome that binds the tab shows it, so a chrome
    /// that goes takes none away (a pane torn down when its workspace hibernates; before, the rebuilt pane showed a
    /// page that never loads with no word why).
    var notice: (text: String, action: (title: String, run: () -> Void)?, untilResolved: Bool)?

    /// Shows `text` over the tab's page now, or when the tab next shows. It ends after its time
    /// (`BrowserNoticeView.shownDuration`); `untilResolved` (a tab that waits for Chromium) has no time of its own: it
    /// stays, on every pane that shows the tab, until the person closes it or ``hideNotice(saying:)``.
    public func showNotice(_ text: String, action: (title: String, run: () -> Void)? = nil, untilResolved: Bool = false) {
        notice = (text, action, untilResolved)
        chrome?.showNotice(text, action: action, stays: untilResolved)
    }

    /// Takes the notice away, shown or waiting, while it still says `text` (a notice whose condition
    /// ended; one that says something else since stays).
    public func hideNotice(saying text: String) {
        if notice?.text == text { notice = nil }
        if chrome?.noticeText == text { chrome?.hideNotice() }
    }

    /// The notice over the tab's page, shown or waiting (diagnostics, the import offer's check).
    public var noticeText: String? { chrome?.noticeText ?? notice?.text }
    /// The omnibar as the tab left it: its address, or the text typed and left there, with its selection.
    var omnibar: OmnibarState?
    /// The find pill showed, with this query and match-case setting.
    var find: (query: String, matchCase: Bool)?
    var isOmnibarHidden = false
    var wakingAddress: BrowserTabState?
    /// Last website chrome color and host shown for this tab so hibernation, wakes, and tab switches never flash.
    public private(set) var lastSiteChromeARGB: UInt32?
    private var lastSiteChromeHost: String?

    public func rememberSiteChrome(_ argb: UInt32, for url: URL?) {
        lastSiteChromeARGB = argb
        lastSiteChromeHost = url?.host()?.lowercased()
    }

    func carriedSiteChromeARGB(for url: URL?) -> UInt32? {
        guard let argb = lastSiteChromeARGB else { return nil }
        guard let host = url?.host()?.lowercased(), let remembered = lastSiteChromeHost else { return argb }
        return host == remembered ? argb : nil
    }
    /// Whether this tab has the keyboard in its window: its page, address bar, find bar or docked DevTools.
    /// The host writes it from the window's focus (``BrowserEntry/followKeyboard(focusedTab:key:window:)``);
    /// the cookie import card shows only while it is true, never over a terminal, chat or Home.
    public var hasKeyboard = false {
        didSet { if hasKeyboard != oldValue { chrome?.syncPageOverlays() } }
    }
    /// The chrome a cookie import offer waits in, hidden, for this tab (`BrowserCookieImportCard.heldFor`).
    weak var cookieOfferHolder: BrowserChromeView?

    public init() {}
}

extension BrowserChromeView {
    /// Shows `tab` with its own toolbar state `state` (`BrowserChromeTabSwitch`): a tab switch in a pane whose tabs share this chrome.
    public func bind(_ tab: any BrowserTab, state: BrowserChromeTabState) { BrowserChromeTabSwitch(chrome: self).bind(tab, state) }

    /// Whether this chrome shows `state` now: a tab whose state moved to another tab id (a new tab's stand-in replaced by
    /// the daemon's tab, `TabContentCache.moveBrowser`) is the same tab here, so its omnibar keeps the keyboard and its text.
    ///
    /// - Parameter state: The toolbar state of the tab the pane is about to show.
    /// - Returns: True when ``bind(_:state:)`` would change nothing.
    public func shows(_ state: BrowserChromeTabState) -> Bool { boundState === state }
}

/// A tab switch in a shared chrome (`BrowserChromeView.bind(_:state:)`). The tab that leaves keeps its state and its
/// page, hidden in the page area (no window move on the way back; a Chromium page conceals itself when hidden). The
/// same state with another page is that tab's page replaced (a woken hibernated page): the old page leaves, as with `tab =`.
@MainActor
struct BrowserChromeTabSwitch {
    let chrome: BrowserChromeView

    func bind(_ tab: any BrowserTab, _ state: BrowserChromeTabState) {
        state.loads.follow(tab)
        // A new tab's wait ends (`awaitNewTab`): the leaving tab's state is saved already, its page hidden.
        let awaited = chrome.isAwaitingTab
        if awaited { chrome.isAwaitingTab = false }
        guard state !== chrome.boundState else {
            if awaited {
                // The same tab again (the new tab went before its page came): what it showed comes back.
                restore(from: state, for: tab)
                BrowserChromeTabHooks(chrome: chrome, state: state).apply()
                chrome.toolbarButtons.bind(tab, modes: state.modes)
                chrome.render()
                chrome.bindProgressLine()
                BrowserWakingAddress.syncAnnotatePage(on: chrome, tab: tab, designMode: state.modes.designMode)
                chrome.updateMachineBadge()
                BrowserPageArea(container: chrome.contentContainer).show(chrome.tab.contentView)
                restoreFind(state)
                restoreCookieOffer(state, moved: nil)
                chrome.syncToolbarChromeTheme(animated: false)
            }
            if tab !== chrome.tab { chrome.tab = tab }
            return
        }
        let leaving = chrome.tab, parks = chrome.boundState != nil
        if let previous = chrome.boundState {
            if !awaited { save(into: previous) }
            previous.chrome = nil
        }
        // The tab moved here from another pane: that chrome hands over what it shows for it (a cookie import offer it
        // holds for the tab comes along), then lets it go.
        let other = state.chrome
        if let other { BrowserChromeTabSwitch(chrome: other).save(into: state) }
        let movedOffer = state.cookieOfferHolder.flatMap { $0 === chrome ? nil : $0.takeHeldCookieOffer(for: state) }
        if let other { BrowserChromeTabSwitch(chrome: other).release(state) }
        state.chrome = chrome
        chrome.boundState = state
        let seededURL = restore(from: state, for: tab)
        BrowserChromeTabHooks(chrome: chrome, state: state).apply()
        if let seededURL { state.onPageURLChange?(seededURL) }
        // Before the page binds: the toolbar's modes become this tab's, and the leaving tab's stay as they were.
        chrome.toolbarButtons.bind(tab, modes: state.modes)
        if tab === leaving {
            chrome.attach(tab, replacing: tab)
        } else {
            // A chrome that let its tab go shows an empty page (`release`): it leaves; a tab's page stays, hidden.
            if !parks { BrowserPageArea(container: chrome.contentContainer).leave(leaving.contentView, parks: false) }
            chrome.parksLeavingPage = true
            chrome.tab = tab
            chrome.parksLeavingPage = false
        }
        restoreFind(state)
        restoreCookieOffer(state, moved: movedOffer)
    }

    /// The cookie import offer the tab left (it shows once per launch): shown again; one held for a tab that closed goes.
    private func restoreCookieOffer(_ state: BrowserChromeTabState, moved: BrowserCookieImportCard?) {
        state.cookieOfferHolder = nil
        if let moved { chrome.showCookieImportOffer(moved.offer) { moved.onChoice?($0) } }
        guard let card = chrome.currentCookieImportCard, card.isHidden else { return }
        if card.heldFor === state {
            card.heldFor = nil
            card.isHidden = false
            chrome.syncPageOverlays()
        } else if card.heldFor == nil {
            chrome.hideCookieImportOffer()
        }
    }

    /// A new tab of the pane waits for its page: saves the leaving tab's state, clears its badges and hidden state.
    func awaitNewTab() {
        guard let state = chrome.boundState, !chrome.isAwaitingTab else { return }
        save(into: state)
        chrome.extensionToolbar.hidePopups()
        chrome.pageInfoIfMade?.close()
        BrowserPageArea(container: chrome.contentContainer).leave(chrome.tab.contentView, parks: true)
        let bar = chrome.addressBar
        bar.restore(OmnibarState())
        bar.setMachineBadge(nil, help: nil)
        bar.setEgressSwitch(nil)
        bar.setBookmarkStar(.hidden)
        bar.setAnnotatePage(available: false, on: false)
        chrome.showsFocusModeIndicator = false
        chrome.isOmnibarHidden = false
        chrome.wakingAddress = nil
        chrome.setToolbarHidden(chrome.wantsToolbarHidden)
        chrome.isAwaitingTab = true
        chrome.syncToolbarChromeTheme(animated: false)
    }

    /// The tab that leaves: what its toolbar shows goes into its state.
    func save(into state: BrowserChromeTabState) {
        state.omnibar = chrome.addressBar.endEditingForTabSwitch()
        if let shown = chrome.shownFindBar {
            state.find = (shown.pill.query, shown.pill.matchCase)
            shown.isHidden = true
        } else {
            state.find = nil
        }
        // The notice stays with the tab (`BrowserChromeTabState.notice`): one shown on the chrome alone is the tab's now.
        if let notice = chrome.currentNotice, !notice.isDismissing {
            state.notice = (notice.text, notice.action, notice.stays)
            notice.stopTimer()  // its full time starts over when its tab shows again
            chrome.pageOverlays.remove(notice)
        }
        // The cookie import offer waits, hidden, for its tab (it shows once per launch).
        if let card = chrome.currentCookieImportCard, card.wasSeen {
            chrome.hideCookieImportOffer()  // seen: another tab showing closes it (``BrowserCookieImportCard/wasSeen``)
        } else if let card = chrome.currentCookieImportCard, !card.isHidden {
            card.heldFor = state
            state.cookieOfferHolder = chrome
            card.isHidden = true
            chrome.syncPageOverlays()
        }
        state.isOmnibarHidden = chrome.isOmnibarHidden
        state.wakingAddress = chrome.wakingAddress
    }

    /// The tab that shows: its own toolbar state, before the page binds and renders.
    /// Returns the synthesized URL when `state.omnibar == nil` (first-time bind of a background tab) so
    /// the caller notifies `onPageURLChange` once hooks are applied.
    @discardableResult
    private func restore(from state: BrowserChromeTabState, for tab: (any BrowserTab)? = nil) -> URL? {
        let shown = tab.map { BrowserWakingAddress.shownState(for: $0.state, holding: state.wakingAddress) }
        let shownURL = shown.flatMap(BrowserChromeView.omnibarURL(for:))
        let resting = state.omnibar ?? OmnibarState(pageURL: shownURL)
        Self.restore(resting, security: shown.map(PageInfoSite.omnibarSecurity(for:)), into: chrome.addressBar)
        chrome.isOmnibarHidden = state.isOmnibarHidden
        chrome.wakingAddress = state.wakingAddress
        chrome.loads = state.loads
        return state.omnibar == nil ? shownURL : nil
    }

    /// The tab's find pill, as it left it: shown with its query, not focused (the page keeps the keyboard).
    private func restoreFind(_ state: BrowserChromeTabState) {
        guard let find = state.find else { return }
        let bar = chrome.findBar
        bar.pill.query = find.query
        bar.pill.matchCase = find.matchCase
        bar.alphaValue = 1
        bar.isHidden = false
        chrome.needsLayout = true
    }
    static func endEditing(in bar: AddressBarView, resignKeyboard: Bool = true) -> OmnibarState {
        bar.pendingSearch = false
        bar.commitMarkedText()
        if resignKeyboard, bar.field.currentEditor() != nil {
            bar.handKeyboardToWindow()
        }
        return bar.controller.endEditingForTabSwitch()
    }

    static func restore(_ resting: OmnibarState, security explicitSecurity: BrowserSecurityState? = nil, into bar: AddressBarView) {
        bar.pendingSearch = false
        var normalized = resting
        normalized.showsFullURLs = bar.suggestionEngine.display.showsFullURLs
        let targetSecurity: BrowserSecurityState = explicitSecurity
            ?? ((normalized.pageURL?.scheme?.lowercased() == "https" && bar.security == .secure) ? .secure : .none)
        let securityChanged = bar.security != targetSecurity
        bar.security = targetSecurity
        bar.reportedURL = normalized.pageURL
        bar.controller.restore(normalized, forceChromeUpdate: securityChanged)
    }
}

public extension AddressBarView {
    /// Ends any active edit, dismisses the suggestion card, and returns the resting `OmnibarState` for the leaving tab.
    @discardableResult func endEditingForTabSwitch(resignKeyboard: Bool = true) -> OmnibarState { BrowserChromeTabSwitch.endEditing(in: self, resignKeyboard: resignKeyboard) }
    /// Puts back the resting omnibar a tab left (`BrowserChromeTabState`).
    func restore(_ resting: OmnibarState) { BrowserChromeTabSwitch.restore(resting, into: self) }
}
