// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics

/// Decides which macOS window layer the agent cursor panel belongs on so it draws on the exact same
/// layer as the window the agent acts on (directly above it, behind any foreground apps covering it),
/// rather than floating on top of unrelated apps. Only an explicit Show Cursor spotlight floats.
enum AgentCursorZOrder {
    /// One on-screen window from `CGWindowListCopyWindowInfo` (front-to-back order).
    struct WindowInfo: Equatable, Sendable {
        var id: CGWindowID
        var pid: pid_t
        var layer: Int
        /// Global desktop coordinates (top-left origin).
        var frame: CGRect
        var alpha: Double
    }

    /// Where the cursor panel should sit in the macOS window server's z-order.
    enum Placement: Equatable, Sendable {
        /// Target window is off-screen (minimized, hidden, another Space) or covered at the cursor
        /// tip by a foreground window: order the panel out.
        case hidden
        /// Target window is visible at the cursor tip: place the panel at `layer`, immediately
        /// above `id`, without `canJoinAllSpaces`, so windows in front naturally cover the cursor.
        case aboveWindow(id: CGWindowID, layer: Int)
        /// Explicit Show Cursor spotlight: float over every window so the person can find it.
        case alwaysOnTop
    }

    /// Reads the current on-screen window stack (front-to-back, global top-left coordinates).
    static func onScreenWindows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        var out: [WindowInfo] = []
        out.reserveCapacity(list.count)
        for item in list {
            guard let id = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let x = (bounds["X"] as? NSNumber)?.doubleValue,
                  let y = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let w = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let h = (bounds["Height"] as? NSNumber)?.doubleValue else { continue }
            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            out.append(WindowInfo(id: id, pid: pid, layer: layer, frame: CGRect(x: x, y: y, width: w, height: h), alpha: alpha))
        }
        return out
    }

    /// macOS system chrome begins at `kCGDockWindowLevel` (20): Dock (20), Notification Center
    /// (23), Menubar (24), status indicators, etc. Dock and Notification Center own full-screen
    /// transparent `alpha == 1.0` windows on every display, so treating them as occluding windows
    /// hides the cursor on every normal/floating/modal app window (layer < 20).
    static let dockLayer: Int = Int(CGWindowLevelForKey(.dockWindow))

    /// The frontmost visible non-own app window containing `desktopTip` (used when an action has
    /// no explicit `window_id`, e.g. screen-coordinate clicks), skipping system chrome layers.
    static func windowAt(_ desktopTip: CGPoint, in windows: [WindowInfo], ownPID: pid_t) -> CGWindowID? {
        windows.first { w in
            w.pid != ownPID && w.layer < dockLayer && w.alpha > 0
                && w.frame.width >= 2 && w.frame.height >= 2 && w.frame.contains(desktopTip)
        }?.id
    }

    /// Computes z-order placement for a cursor at `desktopTip` targeting `windowID`.
    static func placement(at desktopTip: CGPoint, windowID: CGWindowID?, in windows: [WindowInfo],
                          ownPID: pid_t, spotlight: Bool = false) -> Placement {
        if spotlight { return .alwaysOnTop }
        guard let wid = windowID ?? windowAt(desktopTip, in: windows, ownPID: ownPID),
              let idx = windows.firstIndex(where: { $0.id == wid }) else { return .hidden }
        let target = windows[idx]
        let occluded = windows[..<idx].contains { w in
            w.pid != ownPID && w.alpha > 0 && w.frame.width >= 2 && w.frame.height >= 2
                && w.layer >= target.layer && (w.layer < dockLayer || target.layer >= dockLayer)
                && w.frame.contains(desktopTip)
        }
        return occluded ? .hidden : .aboveWindow(id: wid, layer: target.layer)
    }

    /// Applies `placement` to `panel` without activating this process.
    @MainActor static func apply(_ placement: Placement, to panel: NSPanel) {
        switch placement {
        case .hidden:
            panel.orderOut(nil)
        case .aboveWindow(let id, let layer):
            // Keep `.canJoinAllSpaces` and `.fullScreenAuxiliary` so the panel can render on
            // secondary displays ("Displays have separate Spaces") and full-screen Spaces; z-order
            // stays pinned directly above `id` (behind foreground apps) via `level` and `order`.
            let behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let targetLevel = NSWindow.Level(rawValue: layer)
            if panel.isFloatingPanel { panel.isFloatingPanel = false }
            if panel.collectionBehavior != behavior { panel.collectionBehavior = behavior }
            if panel.level != targetLevel { panel.level = targetLevel }
            panel.order(.above, relativeTo: Int(id))
        case .alwaysOnTop:
            let behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let targetLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
            if !panel.isFloatingPanel { panel.isFloatingPanel = true }
            if panel.collectionBehavior != behavior { panel.collectionBehavior = behavior }
            if panel.level != targetLevel { panel.level = targetLevel }
            panel.orderFrontRegardless()
        }
    }

    /// Tracks one session cursor's target window and desktop tip, re-applying z-order every 100 ms
    /// while visible so covering, minimizing, hiding, or raising windows updates the cursor layer.
    @MainActor final class Tracker {
        private static let refreshInterval: TimeInterval = 0.1
        private(set) var targetWindowID: CGWindowID?
        private var desktopTip: CGPoint?
        private(set) var spotlightMode = false
        private var spotlightDuration: TimeInterval = AgentCursorOverlay.spotlightHold
        private weak var panel: NSPanel?
        private var timer: Timer?
        private var spotlightTimer: Timer?

        func note(_ event: AgentCursorEvent) {
            spotlightMode = false
            spotlightTimer?.invalidate()
            spotlightTimer = nil
            if !event.ends { targetWindowID = event.windowID }
            if let at = event.at {
                desktopTip = at
            } else if let rect = event.rect {
                desktopTip = CGPoint(x: rect.midX, y: rect.midY)
            }
        }

        func noteSpotlight(desktopTip: CGPoint?, duration: TimeInterval = AgentCursorOverlay.spotlightHold) {
            spotlightMode = true
            spotlightDuration = duration
            timer?.invalidate()
            timer = nil
            spotlightTimer?.invalidate()
            spotlightTimer = nil
            if let desktopTip { self.desktopTip = desktopTip }
        }

        func apply(to panel: NSPanel?) {
            self.panel = panel
            guard let panel else { return }
            refresh(panel: panel)
            if spotlightMode {
                spotlightTimer?.invalidate()
                spotlightTimer = Timer.scheduledTimer(withTimeInterval: spotlightDuration, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.endSpotlight() }
                }
                return
            }
            guard timer == nil else { return }
            // Re-check target window visibility/z-order every 100 ms while resting on screen.
            timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshCurrentPanel() }
            }
        }

        func endSpotlight() {
            spotlightTimer?.invalidate()
            spotlightTimer = nil
            guard spotlightMode else { return }
            spotlightMode = false
            apply(to: panel)
        }

        private func refreshCurrentPanel() {
            guard let panel else {
                timer?.invalidate()
                timer = nil
                return
            }
            refresh(panel: panel)
        }

        private func refresh(panel: NSPanel) {
            if spotlightMode {
                AgentCursorZOrder.apply(.alwaysOnTop, to: panel)
                return
            }
            guard let desktopTip else { return }
            let windows = AgentCursorZOrder.onScreenWindows()
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let resolved = targetWindowID ?? AgentCursorZOrder.windowAt(desktopTip, in: windows, ownPID: ownPID)
            if targetWindowID == nil, let resolved { targetWindowID = resolved }
            let placement = AgentCursorZOrder.placement(at: desktopTip, windowID: resolved, in: windows, ownPID: ownPID)
            AgentCursorZOrder.apply(placement, to: panel)
        }

        func stop() {
            timer?.invalidate()
            timer = nil
            spotlightTimer?.invalidate()
            spotlightTimer = nil
            panel = nil
            targetWindowID = nil
            desktopTip = nil
            spotlightMode = false
        }
    }
}
