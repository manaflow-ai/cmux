import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// Back, Forward and Reload as Chrome 156's (back_forward_button.cc, reload_button.cc): a middle-click or a
/// Command-click opens the target in a new background tab (Shift with it: a foreground tab; Shift alone: a new
/// window), Shift-click on Reload is a hard reload, and each button has Chrome's tooltip.
extension BrowserChromeView {
    /// Wires the three buttons' clicks, middle-clicks, tooltips and Reload's mode rules.
    func installNavigationButtons() {
        backButton.target = self
        forwardButton.target = self
        reloadButton.target = self
        backButton.action = #selector(goBackClicked)
        forwardButton.action = #selector(goForwardClicked)
        reloadButton.action = #selector(reloadClicked)
        backButton.onMiddleClick = { [weak self] in self?.navigate(.back, event: $0) }
        forwardButton.onMiddleClick = { [weak self] in self?.navigate(.forward, event: $0) }
        reloadButton.onMiddleClick = { [weak self] in self?.navigate(.reload, event: $0) }
        for button in [backButton, forwardButton, reloadButton] { button.showsToolTip = true }
        backButton.toolTipText = Strings.toolTipBack
        forwardButton.toolTipText = Strings.toolTipForward
        reloadButton.tracksHoverWhileDisabled = true
        reloadButton.onHoverChange = { [weak self] hovering in if !hovering { self?.reloadMode.pointerExited() } }
        reloadMode.isHovered = { [weak self] in self?.reloadButton.isHovering ?? false }
        reloadMode.isMenuShowing = { [weak self] in self?.reloadButton.isMenuOpen ?? false }
        reloadMode.apply = { [weak self] in self?.applyReloadMode() }
        applyReloadMode()
    }

    /// The tab's DevTools are open: Chrome's Reload then has its menu (`ReloadButton::ShouldShowMenu`).
    var isDevToolsAttached: Bool {
        if let hosting = tab as? any BrowserDevToolsHosting { return hosting.devTools.isOpen }
        return (tab as? WebKitTab)?.isInspectorVisible ?? false
    }

    /// Reload's icon, label, tooltip and enabled state for the mode it shows now.
    func applyReloadMode() {
        let stop = reloadMode.visible == .stop
        reloadButton.setIcon(stop ? .browserToolbarStop : .browserToolbarReload, label: stop ? Strings.stop : Strings.reload)
        reloadButton.toolTipText = stop ? Strings.toolTipStop : isDevToolsAttached ? Strings.toolTipReloadWithMenu : Strings.toolTipReload
        reloadButton.isEnabled = reloadMode.isEnabled
    }

    enum NavigationButton { case back, forward, reload }

    @objc func goBackClicked() { navigate(.back, event: Self.clickEvent) }
    @objc func goForwardClicked() { navigate(.forward, event: Self.clickEvent) }
    @objc func reloadClicked() { navigate(.reload, event: Self.clickEvent) }

    /// The mouse click that sent a button's action; nil for a keyboard or accessibility press (no modifiers apply).
    private static var clickEvent: NSEvent? {
        guard let event = NSApp.currentEvent, [.leftMouseUp, .leftMouseDown].contains(event.type) else { return nil }
        return event
    }

    /// A click on Back, Forward or Reload. Stop stops (whatever the modifiers). Reload while the double-click
    /// interval of the last reload runs does nothing (Chrome's double-click guard).
    func navigate(_ button: NavigationButton, event: NSEvent?) {
        var modifiers = event?.modifierFlags ?? []
        let middle = event?.type == .otherMouseUp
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
        if let disposition = BrowserNewTabDisposition.toolbarClick(middle: middle, modifiers: modifiers),
           let url = destination(of: button) {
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
    private func destination(of button: NavigationButton) -> URL? {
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

/// Chrome's Reload/Stop rules (`ReloadButton::ChangeMode`): when a load ends under the pointer, Stop stays (disabled)
/// until the pointer leaves or 1350 ms pass, so a second click meant for Stop does not reload; after a reload click
/// the button does not turn into Stop under the pointer, and ignores clicks, for the double-click interval.
@MainActor
final class ReloadButtonMode {
    enum Mode { case reload, stop }
    enum Press { case reload, stop, ignored }

    /// The mode on screen.
    private(set) var visible = Mode.reload
    /// The page's mode (loading or not).
    private var intended = Mode.reload
    private(set) var isEnabled = true
    var isHovered: () -> Bool = { false }
    var isMenuShowing: () -> Bool = { false }
    /// Shows `visible` and `isEnabled` on the button.
    var apply: () -> Void = {}
    private let doubleClick = DemandTimer(owner: "ReloadButtonMode.doubleClick")
    private let modeSwitch = DemandTimer(owner: "ReloadButtonMode.modeSwitch")
    /// Chrome's hold of Stop under the pointer (`mode_switch_timer_delay_`).
    static let stopHold: Duration = .milliseconds(1350)

    /// The page started (`.stop`) or ended (`.reload`) a load; `force` shows it now.
    func change(to mode: Mode, force: Bool = false) {
        intended = mode
        if force || !isHovered() || (mode == .stop ? !doubleClick.isScheduled : visible != .stop) {
            doubleClick.cancel()
            modeSwitch.cancel()
            show(mode, enabled: true)
        } else if visible != .reload {
            // A load ended under the pointer: Stop stays, disabled, until the pointer leaves or the hold ends.
            show(visible, enabled: false)
            if !modeSwitch.isScheduled {
                modeSwitch.schedule(after: Self.stopHold) { @MainActor [weak self] in
                    guard let self else { return }
                    change(to: intended, force: true)
                }
            }
        }
    }

    func pointerExited() {
        if !isMenuShowing() { change(to: intended, force: true) }
    }

    /// A click: Stop stops and shows Reload at once; Reload reloads unless the last reload's double-click interval
    /// still runs.
    func pressed() -> Press {
        if visible == .stop {
            change(to: .reload, force: true)
            return .stop
        }
        guard !doubleClick.isScheduled else { return .ignored }
        doubleClick.schedule(after: .seconds(NSEvent.doubleClickInterval)) { @MainActor [weak self] in
            guard let self, !isMenuShowing() else { return }
            change(to: intended)
        }
        return .reload
    }

    private func show(_ mode: Mode, enabled: Bool) {
        guard mode != visible || enabled != isEnabled else { return }
        visible = mode
        isEnabled = enabled
        apply()
    }
}
