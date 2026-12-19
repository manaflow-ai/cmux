import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxRemoteLayerWire

/// One set of observers for the whole app. Sleep, a sleeping display and a
/// switched-out login session can overlap. Only the final wake resumes work.
@MainActor
final class RemoteLayerLifecycle {
    private var observers: [MainActorObservation] = []
    private weak var panes: RemoteLayerPanes?
    private var away = Set<Notification.Name>()
    private var active = false
    private var appearance: RemoteLayerMessage.Appearance?
    var started: Bool { panes != nil }

    func start(_ panes: RemoteLayerPanes, app: NotificationCenter = .default,
               workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.panes = panes
        active = NSApp?.isActive == true
        updateAppearance()
        for (name, value) in [(NSApplication.didBecomeActiveNotification, true),
                              (NSApplication.didResignActiveNotification, false)] {
            observers.append(MainActorObservation(name, center: app) { [weak self] in
                guard let self, self.active != value else { return }
                self.active = value
                self.panes?.notifyHelpers(.init(event: value ? .cmuxActive : .cmuxInactive))
            })
        }
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(MainActorObservation(name, center: app) { [weak panes] in
                guard let panes else { return }
                for session in panes.sessions.values { session.reportVisibility() }
            })
        }
        for (leave, resume) in [(NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
                                (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
                                (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)] {
            observers.append(MainActorObservation(leave, center: workspace) { [weak self] in
                guard let self, self.away.insert(leave).inserted, self.away.count == 1 else { return }
                self.panes?.notifyHelpers(.init(event: .idle))
            })
            observers.append(MainActorObservation(resume, center: workspace) { [weak self] in
                guard let self, self.away.remove(leave) != nil, self.away.isEmpty else { return }
                self.panes?.notifyHelpers(.init(event: .resumed))
            })
        }
    }

    func configure(_ runtime: RemoteLayerHelperRuntime) {
        runtime.active = active
        runtime.idle = !away.isEmpty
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
        else if view.window == nil || view.workspaceHidden(view) { reason = .workspaceSwitched }
        else if view.isHiddenOrHasHiddenAncestor { reason = .tabSwitched }
        else if view.window?.occlusionState.contains(.visible) != true { reason = .occluded }
        else { reason = nil }
        let hasFocus = focused ?? (view.window?.firstResponder === view)
        setSurfaceState(reason != nil ? .hidden : (hasFocus ? .focused : .visible), reason: reason)
    }
}
