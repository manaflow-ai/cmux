import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import CmuxRemoteLayerWire

/// The app's presence (``AppPresence``, one set of observers for the whole app) told to every helper. Sleep, a
/// sleeping display and a switched-out login session can overlap: only the final wake resumes work. Whether a pane
/// shows rides its window's occlusion (``RemoteLayerPaneView``), which hiding the app and minimizing change too.
@MainActor
final class RemoteLayerLifecycle {
    private var presence: AppPresence?
    private weak var panes: RemoteLayerPanes?
    private(set) var away = false
    private var active = false
    private var appearance: RemoteLayerMessage.Appearance?
    var started: Bool { panes != nil }

    func start(_ panes: RemoteLayerPanes, presence: AppPresence) {
        self.panes = panes
        self.presence = presence
        active = NSApp?.isActive == true
        away = presence.isAway
        updateAppearance()
        presence.subscribe(self) { [weak self, weak presence] event in
            guard let self, let presence else { return }
            switch event {
            case .activated, .deactivated:
                let value = event == .activated
                guard active != value else { return }
                active = value
                self.panes?.notifyHelpers(.init(event: value ? .cmuxActive : .cmuxInactive))
                self.panes?.reportVisibility()
            case .away, .back:
                guard away != presence.isAway else { return }
                away = presence.isAway
                self.panes?.notifyHelpers(.init(event: away ? .idle : .resumed))
                self.panes?.reportVisibility()
            }
        }
    }

    func configure(_ runtime: RemoteLayerHelperRuntime) {
        runtime.active = active
        runtime.idle = away
        runtime.initialAppearance = appearance
    }

    func updateAppearance() {
        let tokens = ThemeScope.app.tokens
        let look = RemoteLayerMessage.Appearance(dark: tokens.isDark, background: RemoteLayerPaneView.hex(tokens.contentBackground),
                                                 foreground: RemoteLayerPaneView.hex(tokens.textPrimary), accent: RemoteLayerPaneView.hex(tokens.accent))
        guard look != appearance else { return }
        appearance = look
        panes?.notifyHelpers(.init(event: .appearance, appearance: look))
    }
}

extension RemoteLayerPanes {
    public func appearanceChanged() {
        lifecycle.updateAppearance()
        for session in sessions.values { session.view.reportAppearance() }
    }
}

extension RemoteLayerPanes {
    /// Each pane tells its helper again whether it shows, which depends on the app being active and the display awake too.
    func reportVisibility() {
        for session in sessions.values { session.reportVisibility() }
    }
}

extension RemoteLayerPaneSession {
    /// Whether the person cannot see `window`, so the helper may stop drawing. A hidden helper shows nothing, so a wrong
    /// answer is a blank pane, and macOS gives wrong ones: it can leave a window in plain sight without `.visible` for
    /// tens of seconds after it shows, and report it covered again when another app takes the keyboard (a plain AppKit
    /// window too, macOS 27.2.1, 2026-12-23: first panes blank for 17 to 78 seconds). So a missing `.visible` counts only
    /// when the window list agrees that other windows hide all of it, and never for the window the person works in. With
    /// the display asleep or the window on another Space nobody sees it, and macOS's word stands.
    private func isCovered(_ window: NSWindow) -> Bool {
        if window.occlusionState.contains(.visible) { return false }
        if owner?.lifecycle.away == true || !window.isOnActiveSpace { return true }
        if NSApp?.isActive == true, window.isKeyWindow || window.isMainWindow { return false }
        // A window not on screen: out of sight if it was shown before, and about to show if not.
        guard window.isVisible else { return FrameScheduler.windowIsOutOfSight(window) }
        return isBehindOthers(window)
    }

    /// Tells the helper whether the person can see the pane. Every event that changes the answer calls this: the
    /// window's occlusion report, its keyboard, the app, the display, the Space and the pane's own tab.
    func reportVisibility(focused: Bool? = nil) {
        guard runtime != nil, helloSent else { return }
        let reason: RemoteLayerMessage.SurfaceStateReason?
        if NSApp?.isHidden == true { reason = .appHidden }
        else if view.window?.isMiniaturized == true { reason = .windowMinimized }
        else if view.window == nil || view.isParkedOrHasParkedAncestor { reason = .workspaceSwitched }
        else if view.isHiddenOrHasHiddenAncestor { reason = .tabSwitched }
        else if let window = view.window, isCovered(window) { reason = .occluded }
        else { reason = nil }
        let hasFocus = focused ?? (view.window?.firstResponder === view)
        setSurfaceState(reason != nil ? .hidden : (hasFocus ? .focused : .visible), reason: reason)
    }
}
