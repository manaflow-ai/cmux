public import AppKit; public import CmuxNextWakeups
public import CmuxNextBrowser
import CmuxNextCompat
public import CmuxNextDesign

/// The window of one popup page (`window.open` with window features: OAuth
/// sign-in, payment, an extension's popup window), built like Chrome's
/// `Browser::TYPE_POPUP` window on macOS:
///
/// - An independent top-level window, not a child of its opener's window
///   (`BrowserWidget::InitBrowserWidget` sets no parent): it moves, hides
///   and minimizes on its own, appears in the Window menu, and stays open
///   when the opener closes.
/// - The system title bar with the page title and all three traffic lights
///   in their standard place (`BrowserNativeWidgetMac` uses
///   `Titled|Closable|Miniaturizable|Resizable`;
///   `BrowserFrameViewMac::GetCaptionButtonBounds` is empty for popups).
/// - A toolbar that is only the location bar
///   (`ToolbarView::DisplayMode::kLocation`, `kLocationBarHeight` 34 pt),
///   then a 1 pt separator and the page. The location bar is the browser
///   tab's omnibar (`OmnibarToolbarView`/`AddressBarView`, the same view,
///   chip, URL styling, selection, suggestions and keys; user, 2026-10-19:
///   "omnibar for popover web windows need to reuse the same omnibar code").
///   A page popup's address is editable like a tab's; a system sign-in
///   window's is read-only (`readOnlyAddress`).
/// - A system sign-in window's row also has Back, Forward and Reload
///   (`navigation`): a sign-in that moved on to a provider's page (GitHub,
///   Google, Apple, SSO) gets back to the service's own sign-in choices
///   instead of only Cancel. Cmd-[ and Cmd-] go back and forward in every
///   popup, as in Chrome's popup windows.
/// - Fullscreen hides the location bar (`PopupBrowserSupportsWindowFeature`).
/// - Escape stops a load and never closes the window
///   (`IDC_CLOSE_FIND_OR_STOP`); Cmd-W and `window.close()` close it.
public final class BrowserPopupWindow: NSWindow {
    /// The toolbar under the title bar: the location bar, with the 1 pt
    /// separator to the page inside it so the page gets the size it asked for.
    /// 34 pt around the 28 pt Standard omnibar; it grows with the bar's density
    /// and `browser.omnibar.height` (`OmnibarMetrics`), so the bar never clips.
    static var toolbarHeight: CGFloat { OmnibarMetrics.current.barHeight + 6 }
    static let separatorHeight: CGFloat = 1
    static let styles: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

    /// The system title bar's height for this style (Chrome does not hard-code it).
    static var titlebarHeight: CGFloat {
        let content = CGRect(x: 0, y: 0, width: 400, height: 400)
        return NSWindow.frameRect(forContentRect: content, styleMask: styles.subtracting(.fullSizeContentView)).height - content.height
    }

    /// Everything above the page: the title bar and the toolbar.
    public static var chromeHeight: CGFloat { titlebarHeight + toolbarHeight }

    public let page: any BrowserTab
    public var onClose: (() -> Void)?
    /// Set for a system sign-in window (`WebAuthSessionWindow`), where
    /// Escape cancels like the system sheet's Cancel button; a page's popup
    /// leaves it nil and follows Chrome.
    public var onEscape: (() -> Void)?
    /// The toolbar row: the browser tab's omnibar.
    public let locationBar: OmnibarToolbarView
    /// The omnibar of the row.
    public var addressBar: AddressBarView { locationBar.addressBar }
    /// Connects the omnibar to the page (URL, security, page info, loads).
    public let omnibar: OmnibarTabBinding
    private var observation: Task<Void, Never>?
    /// Shows the page's pending prompts (a custom-scheme link's question, a JavaScript dialog): a popup has no tab chrome.
    private var prompts: BrowserPromptPresenter?
    private var sizeObservation: Task<Void, Never>?
    private let separator = NSBox()
    private var toolbarHeightConstraint: NSLayoutConstraint?
    private var fullscreenObservers: [MainActorObservation] = []
    private var focusingAddressBar = false

    /// Where the popup may live among Spaces. Like any Chrome window it can go full screen itself. Over a full-screen
    /// opener it floats in the opener's Space at the size it asked for, the way Chrome's popups do
    /// (`can_appear_in_existing_fullscreen_spaces`): AppKit opens a full-screen-primary window of an app whose key
    /// window is full screen in a full-screen Space of its own, so that popup is auxiliary instead.
    public static func collectionBehavior(openerIsFullScreen: Bool) -> NSWindow.CollectionBehavior {
        openerIsFullScreen ? [.fullScreenAuxiliary] : [.fullScreenPrimary]
    }

    /// A popup window showing `page`.
    ///
    /// - Parameters:
    ///   - page: The popup's page.
    ///   - frame: The window frame.
    ///   - suggestionEngine: The omnibar's suggestions (the opener profile's
    ///     engine; a fresh one in tests).
    ///   - readOnlyAddress: True for a system sign-in window, whose address
    ///     can be selected and copied but not edited (navigating away would
    ///     lose the sign-in).
    ///   - navigation: True adds Back, Forward and Reload before the omnibar
    ///     (a system sign-in window); nil follows `readOnlyAddress`.
    ///   - activeLook: The app's ``ActiveLookScope``: the backdrop glass keeps
    ///     its key look while the popup is not key (nil follows the key state).
    public init(page: any BrowserTab, frame: CGRect, suggestionEngine: OmniboxSuggestionEngine = OmniboxSuggestionEngine(),
                readOnlyAddress: Bool = false, navigation: Bool? = nil, activeLook: ActiveLookScope?, makePageInfoWebContent: (@MainActor (BrowserChromeWebPage) -> (any BrowserChromeWebContent)?)? = nil) {
        self.page = page
        locationBar = OmnibarToolbarView(suggestionEngine: suggestionEngine, navigation: navigation ?? readOnlyAddress, paneRow: false)
        locationBar.addressBar.isReadOnly = readOnlyAddress
        locationBar.addressBar.setAccessibilityIdentifier(Self.omnibarIdentifier)
        omnibar = OmnibarTabBinding(addressBar: locationBar.addressBar, tab: page, makePageInfoWebContent: makePageInfoWebContent)
        super.init(contentRect: frame, styleMask: Self.styles, backing: .buffered, defer: false)
        setFrame(frame, display: false)
        isReleasedWhenClosed = false
        isRestorable = false
        titleVisibility = .visible
        titlebarAppearsTransparent = true
        tabbingMode = .disallowed
        collectionBehavior = Self.collectionBehavior(openerIsFullScreen: false)
        contentMinSize = CGSize(width: BrowserPopupWindowGeometry.minimumContent, height: Self.toolbarHeight + 1)
        animationBehavior = Motion.panes.animatesMovement ? .documentWindow : .none
        // Kind `.browserPopup`: the three traffic lights and the one surface
        // background; the opener's scope is adopted when it opens.
        install(kind: .browserPopup, content: makeContent(), scope: .app, activeLook: activeLook)
        title = Self.title(for: page.state)
        if let root = contentView { prompts = BrowserPromptPresenter(tab: page, container: root) }
        locationBar.onBack = { [weak self] in self?.goBack() }
        locationBar.onForward = { [weak self] in self?.goForward() }
        locationBar.onReload = { [weak self] in self?.reload() }
        updateNavigation(page.state)
        observeTitle()
        observeFullscreen()
        observeOmnibarSize()
    }

    /// The location row follows the omnibar's height live (density, `browser.omnibar.height`).
    private func observeOmnibarSize() {
        // task-owner: this window; the loop ends with it (weak self).
        sizeObservation = Task { [weak self] in
            for await _ in ObservationStream({ OmnibarMetrics.current.barHeight }) {
                guard let self else { return }
                contentMinSize.height = Self.toolbarHeight + 1
                if isToolbarShown { toolbarHeightConstraint?.constant = Self.locationRowHeight }
            }
        }
    }

    /// Page title and the navigation buttons, live.
    private func observeTitle() {
        let page = page
        observation = Task { [weak self] in
            for await state in ObservationStream({ page.state }) {
                self?.title = Self.title(for: state)
                self?.updateNavigation(state)
            }
        }
    }

    private func updateNavigation(_ state: BrowserTabState) {
        locationBar.setNavigation(canGoBack: state.canGoBack, canGoForward: state.canGoForward, canReload: state.url != nil)
    }

    // MARK: Navigation

    /// The page's previous entry: from a provider's page back to the
    /// service's own sign-in choices. False when there is none.
    @discardableResult public func goBack() -> Bool {
        guard page.state.canGoBack else { return false }
        page.goBack()
        return true
    }

    /// The page's next entry. False when there is none.
    @discardableResult public func goForward() -> Bool {
        guard page.state.canGoForward else { return false }
        page.goForward()
        return true
    }

    /// Reloads the page (a provider page that stalled).
    public func reload() { page.reload() }

    /// The popup window `window` is, or the one under a Chromium page window
    /// (a system sign-in window is not in ``BrowserPopupWindows``).
    public static func containing(_ window: NSWindow?) -> BrowserPopupWindow? {
        (window as? BrowserPopupWindow) ?? (window?.parent as? BrowserPopupWindow)
    }

    /// Runs the app action the key router resolved for a key in this popup:
    /// Focus Location Bar / Focus Address Bar (Cmd-L) reach this omnibar,
    /// Back, Forward and Reload this page, never the opener's tab. False for
    /// any other action, which goes on as before.
    public func perform(command: String) -> Bool {
        switch command {
        case "focusLocation", "focusBrowserAddressBar": focusAddressBar()
        case "browserBack": goBack()
        case "browserForward": goForward()
        case "browserReload": reload()
        default: return false
        }
        return true
    }

    /// A popup's history keys (Chrome's `IDC_BACK`/`IDC_FORWARD` accelerators).
    public enum NavigationKey: Equatable, Sendable { case back, forward }

    /// Cmd-[ goes back and Cmd-] forward; nil for any other key. Pure, so the table is tested.
    public static func navigationKey(characters: String?, modifiers: NSEvent.ModifierFlags) -> NavigationKey? {
        guard modifiers.intersection([.command, .option, .control, .shift]) == .command else { return nil }
        switch characters {
        case "[": return .back
        case "]": return .forward
        default: return nil
        }
    }

    /// Runs a history key for this popup (the window's own key path, and the
    /// app's key router when the page's Chromium window has the keyboard).
    /// True when `event` is one (taken even with no entry to go to, as Chrome does).
    public func performNavigationKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              let key = Self.navigationKey(characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags) else { return false }
        switch key {
        case .back: goBack()
        case .forward: goForward()
        }
        return true
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if performNavigationKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// Chrome's popup window title: the page title alone (no app name on
    /// macOS, `WindowMetadataController::GetWindowTitleFromWebContents`),
    /// else the address as the location bar shows it
    /// (`NavigationEntryImpl::GetTitleForDisplay`), else "Untitled".
    /// The popup omnibar's accessibility identifier (UI tests, `debug.popups`).
    public static let omnibarIdentifier = "cmux.browserPopup.omnibar"

    public static func title(for state: BrowserTabState) -> String {
        if let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        let address = BrowserURLDisplay.displayText(for: state.url)
        return address.isEmpty ? PopupStrings.popupUntitled : address
    }

    private func makeContent() -> NSView {
        let root = ThemeChangeView()
        root.onThemeChange = { [weak self] in self?.applyColors() }
        locationBar.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .custom
        separator.borderWidth = 0
        separator.translatesAutoresizingMaskIntoConstraints = false
        let pageView = page.contentView
        pageView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(locationBar)
        root.addSubview(separator)
        root.addSubview(pageView)
        let height = locationBar.heightAnchor.constraint(equalToConstant: Self.locationRowHeight)
        toolbarHeightConstraint = height
        let top = locationBar.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.titlebarHeight + Self.omnibarTopGap)
        topInset = top
        NSLayoutConstraint.activate([
            // The content reaches the window top so the backdrop paints
            // behind the title bar; the toolbar starts under it.
            top,
            locationBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            locationBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            height,
            separator.topAnchor.constraint(equalTo: locationBar.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: Self.separatorHeight),
            pageView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            pageView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pageView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pageView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        // Chrome gives a popup's keyboard to its page; Cmd-L moves it to the omnibar. Unset, AppKit makes the first
        // key view (the omnibar) first responder when the window shows, with the whole address selected.
        initialFirstResponder = pageView
        return root
    }

    /// Space above the omnibar pill inside the toolbar: the pill (the tab
    /// omnibar's height, 28 pt at Standard) sits centered between the title
    /// bar and the separator.
    static let omnibarTopGap: CGFloat = 3
    /// The omnibar row under `omnibarTopGap`, down to the separator.
    static var locationRowHeight: CGFloat { toolbarHeight - separatorHeight - omnibarTopGap }

    /// The location bar's distance from the window top (the title bar; 0 in
    /// fullscreen, where the title bar slides away).
    private var topInset: NSLayoutConstraint?

    /// Theme colors of the opener's scope (adopted when the popup opens).
    private func applyColors() {
        guard let root = contentView else { return }
        root.performWithTheme {
            separator.fillColor = Palette.separator
        }
    }

    /// Fullscreen shows only the page (Chrome hides a popup's location bar there).
    private func observeFullscreen() {
        let center = NotificationCenter.default
        for (name, isFull) in [(NSWindow.didEnterFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false)] {
            fullscreenObservers.append(MainActorObservation(name, object: self, center: center) { [weak self] in
                self?.showToolbar(!isFull)
            })
        }
    }

    /// Shows or hides the title bar gap, the location bar and its separator.
    public func showToolbar(_ shown: Bool) {
        locationBar.isHidden = !shown
        separator.isHidden = !shown
        toolbarHeightConstraint?.constant = shown ? Self.locationRowHeight : 0
        topInset?.constant = shown ? Self.titlebarHeight + Self.omnibarTopGap : 0
    }

    public var isToolbarShown: Bool { !locationBar.isHidden }

    /// True while a prompt of the page is on screen in this window (`debug.popups`).
    public var showsPrompts: Bool { prompts?.isShowing ?? false }

    /// Escape the page did not use stops a load (Chrome's
    /// `IDC_CLOSE_FIND_OR_STOP`); it never closes the popup, so an Escape
    /// in a sign-in form cannot lose it.
    override public func cancelOperation(_ sender: Any?) {
        if let onEscape { return onEscape() }
        if page.state.isLoading { page.stop() }
    }

    override public func sendEvent(_ event: NSEvent) {
        let onBar = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) && isPointInLocationBar(event.locationInWindow)
        if onBar { focusingAddressBar = true; page.setFocused(false) }
        defer { if onBar { focusingAddressBar = false } }
        super.sendEvent(event)
    }

    private func isPointInLocationBar(_ pointInWindow: NSPoint) -> Bool {
        guard !locationBar.isHidden, let parent = locationBar.superview else { return false }
        return locationBar.frame.contains(parent.convert(pointInWindow, from: nil))
    }

    override public func becomeKey() {
        super.becomeKey()
        let inBar = (firstResponder as? NSView)?.isDescendant(of: locationBar) == true
        let clickingBar = NSApp.currentEvent.map { event in
            [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
                && event.window === self && isPointInLocationBar(event.locationInWindow)
        } ?? false
        guard !focusingAddressBar, !inBar, !clickingBar else { return }
        page.setFocused(true)
    }

    /// Cmd-L (`focusBrowserAddressBar`) while the popup or its page has the
    /// keyboard: the omnibar gets it with the whole address selected, as a
    /// tab's does (a sign-in window's read-only bar too: select and copy).
    /// A Chromium page window holding the keyboard gives it back first.
    public func focusAddressBar() {
        focusingAddressBar = true
        defer { focusingAddressBar = false }
        page.setFocused(false)
        if isVisible, !isKeyWindow { makeKey() }
        addressBar.focus()
    }

    /// Every close path (close button, Cmd-W, `window.close()`) ends here once. The window goes in the frame it closes,
    /// with no fade (CMUX-1257): AppKit's document-window close animation fades a snapshot of the window for about
    /// 300 ms, and with in-tree pages (cmux#72530) that snapshot holds the page, which used to be a child window of its
    /// own that left at once. Attached child page/bubble windows (e.g. extension popouts) are ordered out before
    /// `super.close()` so they do not linger while Chromium finishes closing them.
    override public func close() {
        animationBehavior = .none
        observation?.cancel()
        observation = nil
        sizeObservation?.cancel()
        sizeObservation = nil
        fullscreenObservers.removeAll()
        prompts?.stop()
        prompts = nil
        omnibar.stop()
        for child in childWindows ?? [] where child.sheetParent == nil && (WindowOverlayHost.isPageWindow(child) || child.isChromiumBubbleWindow) {
            child.animationBehavior = .none
            child.orderOut(nil)
        }
        let closed = onClose
        onClose = nil
        super.close()
        closed?()
    }
}
