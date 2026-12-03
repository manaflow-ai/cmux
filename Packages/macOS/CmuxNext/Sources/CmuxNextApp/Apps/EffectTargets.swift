import AppKit
import CmuxNextApps
import CmuxNextTerminal

/// Where the `effect` family (EffectAppOps) plays in this app's windows.
@MainActor
extension AppServices {
    /// The window content and cursor of `terminal` (a `term_…` id) in a window that shows it, or of
    /// the focused terminal of the front window when `terminal` is nil; nil when no visible window
    /// shows it (a background tab, a hidden or occluded window).
    func effectSparksTarget(terminal: String?) -> EffectAppOps.Target? {
        let front = windows.active
        for row in SurfaceDiagnosticsReport.statuses(self) {
            guard let window = row.window.window, window.isVisible, window.occlusionState.contains(.visible),
                  let key = row.pane.currentTabKey,
                  case .terminal(let entry)? = row.pane.existingContent(for: key) else { continue }
            if let terminal {
                guard let (tab, _) = locateTab(key, onMachine: row.pane.daemon.machineID),
                      tab.terminalResourceID?.rawValue == terminal else { continue }
            } else {
                guard row.window === front, row.pane.isFocusedInWorkspace else { continue }
            }
            let surface = entry.session.surfaceView
            guard surface.window === window, !surface.isHiddenOrHasHiddenAncestor,
                  let cursor = surface.cursorRect, let content = window.contentView else { continue }
            let point = content.convert(CGPoint(x: cursor.midX, y: cursor.midY), from: surface)
            return EffectAppOps.Target(host: content, point: point)
        }
        return nil
    }

    /// The front window's content while cmux is the active app: a shake never moves a window the
    /// person is not looking at.
    func effectShakeTarget() -> NSView? {
        guard NSApp.isActive, let window = windows.active?.window, window.isVisible else { return nil }
        return window.contentView
    }
}
