public import AppKit
import CmuxNextDesign

/// Back, Forward and Reload of one browser chrome, as Chrome 156's (back_forward_button.cc, reload_button.cc):
/// a middle-click or a Command-click opens the target in a new background tab (Shift with it: a foreground tab;
/// Shift alone: a new window), Shift- or Control-click on Reload is a hard reload, Reload follows Chrome's
/// Reload/Stop rules (``ReloadButtonMode``), and each button has Chrome's tooltip. The menus are in
/// `BrowserNavigationButtons+Menus`. The chrome owns one and tells it of each load change and tab switch.
@MainActor
public final class BrowserNavigationButtons: NSObject {
    weak var chrome: BrowserChromeView?
    /// Reload's mode on screen and the rules for when it may change.
    let reloadMode = ReloadButtonMode()
    /// The loading state Reload last followed: only a change is passed on, as Chrome's `SetReloadButtonMode` runs
    /// only when loading starts or stops (an unrelated re-render must not end the double-click guard).
    private var followedLoad: Bool?

    enum Button { case back, forward, reload }

    init(chrome: BrowserChromeView) {
        self.chrome = chrome
        super.init()
    }

    var tab: (any BrowserTab)? { chrome?.tab }
    /// The look the menus open in: the toolbar's, at full strength.
    var chromeScope: ThemeScope? { chrome?.themeScope.fullStrength }
    /// Site icons for the history rows (`AddressBarView.rowFavicon`).
    var rowFavicon: ((URL) async -> NSImage?)? { chrome?.addressBar.rowFavicon }

    /// Wires the three buttons' clicks, middle-clicks, menus, tooltips and Reload's mode rules.
    func install() {
        guard let chrome else { return }
        let buttons: [(ChromeIconButton, Button, Selector)] = [
            (chrome.backButton, .back, #selector(backClicked)), (chrome.forwardButton, .forward, #selector(forwardClicked)),
            (chrome.reloadButton, .reload, #selector(reloadClicked)),
        ]
        for (button, kind, action) in buttons {
            button.target = self
            button.action = action
            button.onMiddleClick = { [weak self] in self?.navigate(kind, event: $0) }
            button.showsToolTip = true
        }
        chrome.backButton.toolTipText = Strings.toolTipBack
        chrome.forwardButton.toolTipText = Strings.toolTipForward
        chrome.backButton.menuProvider = { [weak self] in self?.backForwardMenu(forward: false) }
        chrome.forwardButton.menuProvider = { [weak self] in self?.backForwardMenu(forward: true) }
        chrome.reloadButton.menuProvider = { [weak self] in self?.reloadMenu() }
        chrome.reloadButton.tracksHoverWhileDisabled = true
        chrome.reloadButton.onHoverChange = { [weak self] hovering in if !hovering { self?.reloadMode.pointerExited() } }
        reloadMode.isHovered = { [weak chrome] in chrome?.reloadButton.isHovering ?? false }
        reloadMode.isMenuShowing = { [weak chrome] in chrome?.reloadButton.isMenuOpen ?? false }
        reloadMode.apply = { [weak self] in self?.applyReloadMode() }
        applyReloadMode()
    }

    /// The shown tab's loading state, on each render: Reload turns into Stop and back by Chrome's rules. Its tooltip
    /// is read again too (it names the menu while DevTools is open).
    func followLoad(_ loading: Bool) {
        if loading != followedLoad {
            followedLoad = loading
            reloadMode.change(to: loading ? .stop : .reload)
        }
        applyReloadMode()
    }

    /// Another tab is shown: its mode shows at once (Chrome forces the mode on a tab switch), no hold carries over.
    func tabChanged() {
        guard let loading = tab?.state.showsLoad else { return }
        followedLoad = loading
        reloadMode.change(to: loading ? .stop : .reload, force: true)
    }

    /// The tab's DevTools are open: Chrome's Reload then has its menu (`ReloadButton::ShouldShowMenu`).
    var isDevToolsAttached: Bool {
        if let hosting = tab as? any BrowserDevToolsHosting { return hosting.devTools.isOpen }
        return (tab as? WebKitTab)?.isInspectorVisible ?? false
    }

    /// Reload's icon, label, tooltip and enabled state for the mode it shows now.
    private func applyReloadMode() {
        guard let reload = chrome?.reloadButton else { return }
        let stop = reloadMode.visible == .stop
        reload.setIcon(stop ? .browserToolbarStop : .browserToolbarReload, label: stop ? Strings.stop : Strings.reload)
        reload.toolTipText = stop ? Strings.toolTipStop : isDevToolsAttached ? Strings.toolTipReloadWithMenu : Strings.toolTipReload
        reload.isEnabled = reloadMode.isEnabled
    }

    @objc private func backClicked() { navigate(.back, event: Self.clickEvent) }
    @objc private func forwardClicked() { navigate(.forward, event: Self.clickEvent) }
    @objc private func reloadClicked() { navigate(.reload, event: Self.clickEvent) }

    /// The mouse click that sent a button's action; nil for a keyboard or accessibility press (no modifiers apply).
    private static var clickEvent: NSEvent? {
        guard let event = NSApp.currentEvent, [.leftMouseUp, .leftMouseDown].contains(event.type) else { return nil }
        return event
    }

    /// A click on Back, Forward or Reload. Stop stops (whatever the modifiers). Reload while the double-click
    /// interval of the last reload runs does nothing (Chrome's double-click guard).
    func navigate(_ button: Button, event: NSEvent?) {
        guard let tab else { return }
        var modifiers = event?.modifierFlags ?? []
        if button == .reload {
            switch reloadMode.pressed() {
            case .stop: return tab.stop()
            case .ignored: return
            case .reload: break
            }
        }
        // Shift (and Control) with Reload is the hard reload; they do not choose the disposition then.
        let hard = button == .reload && !modifiers.isDisjoint(with: [.shift, .control])
        if hard { modifiers.subtract([.shift, .control]) }
        if let disposition = BrowserNewTabDisposition.toolbarClick(middle: event?.type == .otherMouseUp, modifiers: modifiers),
           let url = destination(of: button, in: tab) {
            tab.delegate?.browserTab(tab, didRequest: .openURL(url, disposition))
            return
        }
        switch button {
        case .back: tab.goBack()
        case .forward: tab.goForward()
        case .reload:
            if hard, let bypassing = tab as? any BrowserCacheBypassingReload { bypassing.reloadBypassingCache() } else { tab.reload() }
        }
    }

    /// The page a new-tab click opens: the entry Back or Forward goes to, or this page for Reload. Nil when the
    /// tab does not list its entries (the click then acts on this tab).
    private func destination(of button: Button, in tab: any BrowserTab) -> URL? {
        switch button {
        case .reload: return tab.state.url
        case .back, .forward:
            guard let list = (tab as? any BrowserBackForwardListing)?.navigationList() else { return nil }
            return (button == .back ? list.back : list.forward).first?.entry.url
        }
    }
}

extension BrowserNewTabDisposition {
    /// Where a click on a toolbar navigation button or its menu row opens, as Chrome's
    /// `ui::DispositionFromEventFlags` on macOS: middle button or Command = a background tab (with Shift: a
    /// foreground tab), Shift alone = a new window. Nil: this tab.
    nonisolated static func toolbarClick(middle: Bool, modifiers: NSEvent.ModifierFlags) -> Self? {
        if middle || modifiers.contains(.command) { return modifiers.contains(.shift) ? .foregroundTab : .backgroundTab }
        return modifiers.contains(.shift) ? .newWindow : nil
    }
}
