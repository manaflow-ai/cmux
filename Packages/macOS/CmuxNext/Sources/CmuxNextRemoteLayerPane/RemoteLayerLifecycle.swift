import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxRemoteLayerWire

/// The app's presence (``AppPresence``, one set of observers for the whole app) told to every helper. Sleep, a
/// sleeping display and a switched-out login session can overlap: only the final wake resumes work. Whether a pane
/// shows rides its window's occlusion (``RemoteLayerPaneView``), which hiding the app and minimizing change too.
@MainActor
final class RemoteLayerLifecycle {
    private var presence: AppPresence?
    private weak var panes: RemoteLayerPanes?
    private var away = false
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
            case .away, .back:
                guard away != presence.isAway else { return }
                away = presence.isAway
                self.panes?.notifyHelpers(.init(event: away ? .idle : .resumed))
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

extension RemoteLayerPaneSession {
    func reportVisibility(focused: Bool? = nil) {
        guard runtime != nil, helloSent else { return }
        let reason: RemoteLayerMessage.SurfaceStateReason?
        if NSApp?.isHidden == true { reason = .appHidden }
        else if view.window?.isMiniaturized == true { reason = .windowMinimized }
        else if view.window == nil || view.isParkedOrHasParkedAncestor { reason = .workspaceSwitched }
        else if (view.sidebarSight as NSView? ?? view).isHiddenOrHasHiddenAncestor { reason = .tabSwitched }
        else if view.window?.occlusionState.contains(.visible) != true { reason = .occluded }
        else { reason = nil }
        let hasFocus = focused ?? (view.window?.firstResponder === view)
        setSurfaceState(reason != nil ? .hidden : (hasFocus ? .focused : .visible), reason: reason)
    }
}
