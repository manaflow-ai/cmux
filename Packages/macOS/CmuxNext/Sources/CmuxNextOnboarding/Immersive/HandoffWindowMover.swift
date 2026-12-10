import AppKit
import ApplicationServices

/// Where to put another app's window so it opens on the display onboarding fills.
nonisolated enum HandoffPlacementMath {
    /// `frame` (AppKit: bottom-left origin on the primary screen) in window-list coordinates
    /// (top-left origin on the primary screen), the space `kCGWindowBounds` and `kAXPosition` use.
    static func windowListRect(_ frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    /// The top-left to move a window at `bounds` to so it sits centered in `visible` (window-list
    /// coordinates of the target display's visible frame), or nil when its center already lies on
    /// the target display (`screen`, window-list coordinates).
    static func destination(for bounds: CGRect, screen: CGRect, visible: CGRect) -> CGPoint? {
        guard !screen.contains(CGPoint(x: bounds.midX, y: bounds.midY)) else { return nil }
        let x = max(visible.minX, visible.midX - bounds.width / 2)
        // Never above the visible top (the menu bar): a window taller than the display keeps its title bar.
        let y = max(visible.minY, visible.midY - bounds.height / 2)
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    /// The index in `screens` (window-list rects) holding `bounds`' center, nil when none does.
    static func screenIndex(of bounds: CGRect, in screens: [CGRect]) -> Int? {
        screens.firstIndex { $0.contains(CGPoint(x: bounds.midX, y: bounds.midY)) }
    }

    /// The index of the window at `origin` (window-list top-left) among `positions`, nil when none sits there:
    /// the hand-off moves only the window it saw, never another of the app's windows in its place.
    static func windowIndex(at origin: CGPoint, in positions: [CGPoint?]) -> Int? {
        positions.firstIndex { $0.map { abs($0.x - origin.x) < 2 && abs($0.y - origin.y) < 2 } ?? false }
    }
}

/// Another app's window the hand-off moved: its pid, where it was, and where it went. It goes back to `from`
/// when the hand-off ends, unless the person moved it meanwhile (it is no longer at `to`).
nonisolated struct HandoffMovedWindow: Equatable, Sendable {
    let pid: pid_t
    let from: CGPoint
    let to: CGPoint
}

/// Finds the hand-off's window (System Settings', or the front window of the app that took the
/// front) and moves it onto onboarding's display. Moving another app's window needs cmux's own
/// Accessibility grant (`AXIsProcessTrusted`); without it the caller moves onboarding instead.
@MainActor
enum HandoffWindowMover {
    enum Outcome: Equatable {
        case placed(OnboardingHandoffPlacement)
        /// Moved onto onboarding's display; it goes back when the hand-off ends.
        case moved(HandoffMovedWindow)
        /// On this other display and not movable.
        case other(NSScreen)

        var value: OnboardingHandoffPlacement {
            switch self {
            case .placed(let placement): placement
            case .moved: .moved
            case .other: .otherDisplay
            }
        }
    }

    static func settingsURL(_ reason: OnboardingHandoffReason) -> URL? {
        let anchor = switch reason {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .fullDiskAccess: "Privacy_AllFiles"
        default: ""
        }
        return anchor.isEmpty ? nil : URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    static func place(_ reason: OnboardingHandoffReason, on screen: NSScreen?, timeoutMs: Int) async -> Outcome {
        guard let screen else { return .placed(.pending) }
        // An agent's login opens its browser page a while after its terminal tab: wait longer for it.
        let bound = reason == .agentSignIn ? timeoutMs * 8 : timeoutMs
        var waited = 0
        while waited <= bound, !Task.isCancelled {
            if let match = await window(for: reason) { return await place(match, on: screen) }
            await OnboardingClock.pause(milliseconds: 100, reason: "handoff-window")
            waited += 100
        }
        return .placed(Self.inApp(reason) ? .inApp : .pending)
    }

    private static func inApp(_ reason: OnboardingHandoffReason) -> Bool {
        reason == .folderAccess || reason == .passwordAuthorization || reason == .importFiles
    }

    /// System Settings' window for its reasons; else the front window of another app in front.
    private static func window(for reason: OnboardingHandoffReason) async -> SettingsWindowMatch? {
        if reason.opensSystemSettings { return await SystemSettingsWindow.frontWindow() }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return await HandoffWindowAX.frontWindow(of: front.processIdentifier)
    }

    private static func place(_ match: SettingsWindowMatch, on screen: NSScreen) async -> Outcome {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let rect = { HandoffPlacementMath.windowListRect($0, primaryHeight: primaryHeight) }
        guard let target = HandoffPlacementMath.destination(for: match.bounds, screen: rect(screen.frame), visible: rect(screen.visibleFrame)) else {
            return .placed(.sameDisplay)
        }
        if match.pid > 0, AXIsProcessTrusted(), await HandoffWindowAX.move(pid: match.pid, from: match.bounds.origin, to: target) {
            return .moved(HandoffMovedWindow(pid: match.pid, from: match.bounds.origin, to: target))
        }
        let screens = NSScreen.screens
        guard let index = HandoffPlacementMath.screenIndex(of: match.bounds, in: screens.map { rect($0.frame) }) else {
            return .placed(.otherDisplay)
        }
        return .other(screens[index])
    }
}

/// The window-server and Accessibility reads and the AX move, off the main actor (an app that does
/// not answer AX holds its caller up to the messaging timeout).
nonisolated enum HandoffWindowAX {
    /// `pid`'s frontmost normal-level on-screen window.
    @concurrent static func frontWindow(of pid: pid_t) async -> SettingsWindowMatch? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list where (info[kCGWindowOwnerPID as String] as? pid_t) == pid && (info[kCGWindowLayer as String] as? Int) == 0 {
            guard let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  bounds.width > 80, bounds.height > 80 else { continue }
            return SettingsWindowMatch(id: number, bounds: bounds, pid: pid)
        }
        return nil
    }

    /// Sets the AX position of `pid`'s window at `origin` to `target`; false when no window of it is there.
    @concurrent static func move(pid: pid_t, from origin: CGPoint, to target: CGPoint) async -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement],
              let index = HandoffPlacementMath.windowIndex(at: origin, in: windows.map(position(of:))) else { return false }
        let window = windows[index]
        var point = target
        guard let axValue = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, axValue) == .success
    }

    /// Puts a moved window back where it was, if it still sits where the hand-off put it.
    @concurrent static func moveBack(_ moved: HandoffMovedWindow) async {
        _ = await move(pid: moved.pid, from: moved.to, to: moved.from)
    }

    private static func position(of window: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &point) else { return nil }
        return point
    }
}
