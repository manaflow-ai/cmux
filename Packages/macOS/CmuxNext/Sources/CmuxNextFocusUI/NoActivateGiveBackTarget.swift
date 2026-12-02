public import AppKit

/// Where no-activate mode hands the keyboard back (`NoActivateKeyboardGuard`): the app that was in front, unless it has
/// no window on screen. Activating such an app (UniversalControl, a menu-bar agent) leaves no key window anywhere, and
/// the system gives the front straight back to cmux: a launch on 2026-11-30 whose previous front app was UniversalControl
/// ended with cmux in front after its give-back. Then it goes to the frontmost app that has a window, else Finder.
public nonisolated struct NoActivateGiveBackTarget: Sendable {
    /// This app's process: never the replacement for a windowless previous app.
    public let me: pid_t

    /// The target for this process, or for `me` (tests).
    public init(me: pid_t = ProcessInfo.processInfo.processIdentifier) {
        self.me = me
    }

    /// `previous` when it owns one of `windowOwners` (the owners of the on-screen normal windows, front to back) or of
    /// `elsewhere` (the owners of normal windows on another Space, or of a full-screen window cmux's Space hides), else
    /// the first of `windowOwners` that is not ``me``, else `finder`. Activating an app whose window is on another Space
    /// takes the person back to that Space, as the hand-back did before it looked at windows.
    public func choose(previous: pid_t?, windowOwners: [pid_t], elsewhere: Set<pid_t> = [], finder: pid_t?) -> pid_t? {
        if let previous, windowOwners.contains(previous) || elsewhere.contains(previous) { return previous }
        return windowOwners.first { $0 != me } ?? finder
    }

    /// Resolves the app to hand the keyboard to in place of `previous` off the main actor (the window server and
    /// LaunchServices), then calls `then` with it there. Nothing when there is no previous app, or when the person
    /// clicked or pressed a modifier key (a Command-Tab ends on one) while it looked: they are choosing an app, and the
    /// hand-back must not take the front from it (review at 9f037de7).
    public func resolve(_ previous: NSRunningApplication?, then: @escaping @Sendable (NSRunningApplication) -> Void) {
        guard let previous else { return }
        let start = ContinuousClock.now
        DispatchQueue.global(qos: .userInitiated).async {
            let target = target(for: previous)
            let looked = (ContinuousClock.now - start).components
            guard !personActed(within: Double(looked.seconds) + Double(looked.attoseconds) * 1e-18) else { return }
            then(target)
        }
    }

    /// The owners of the normal windows (`isNormalWindow`) at the app layer of `windows`, front to back as listed.
    func windowOwners(in windows: [[String: Any]]) -> [pid_t] {
        windows.compactMap { window in
            guard (window[kCGWindowLayer as String] as? Int) == 0, isNormalWindow(window) else { return nil }
            return (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        }
    }

    private func target(for previous: NSRunningApplication) -> NSRunningApplication {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        // A transparent or sliver window on screen (an agent's helper) is no window to give the keyboard to, here as
        // on another Space (review at 9f037de7).
        let owners = windowOwners(in: windows)
        let desktopOwners = windows.compactMap { window -> pid_t? in
            guard let layer = window[kCGWindowLayer as String] as? Int, layer < 0 else { return nil }
            return (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        }
        // Read only when the previous app has no window on this Space: its window on another Space, or in full screen,
        // is not on screen while cmux's Space is (review at f061534e).
        var elsewhere: Set<pid_t> = []
        if !owners.contains(previous.processIdentifier) {
            let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
            let all = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
            elsewhere = Set(windowOwners(in: all))
        }
        // Finder draws the desktop (windows below every app's), so its owner is found there, with no process scan.
        let finder = desktopOwners.lazy.compactMap { NSRunningApplication(processIdentifier: $0) }
            .first { $0.bundleIdentifier == "com.apple.finder" }
        let chosen = choose(previous: previous.processIdentifier, windowOwners: owners, elsewhere: elsewhere,
                            finder: finder?.processIdentifier)
        guard let chosen, chosen != previous.processIdentifier else { return previous }
        if chosen == finder?.processIdentifier, let finder { return finder }
        return NSRunningApplication(processIdentifier: chosen) ?? previous
    }
}

/// A window a person can be given back to: drawn (alpha above 0) and larger than a sliver. A menu-bar agent's
/// off-screen helper window (no alpha, or a 1-point frame) does not count.
private nonisolated func isNormalWindow(_ window: [String: Any]) -> Bool {
    let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0
    guard alpha > 0, let bounds = window[kCGWindowBounds as String] as? [String: Any],
          let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
    return rect.width >= 40 && rect.height >= 40
}

/// Whether the person pressed a mouse button or a modifier key within the last `seconds`, as the system's HID state
/// records it (cmux's synthetic mouse presses are delivered inside the app and do not count).
private nonisolated func personActed(within seconds: Double) -> Bool {
    let kinds: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .flagsChanged]
    return kinds.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < seconds }
}
