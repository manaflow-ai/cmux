public import AppKit

/// Where no-activate mode hands the keyboard back (`NoActivateKeyboardGuard`): the app that was in front, unless
/// it cannot stay in front. An app with no Dock icon or menu bar (an agent: UniversalControl, a menu-bar app) stays
/// in front only while it has a window on screen. Activating it with none leaves no key window anywhere, and the
/// system gives the front straight back to cmux: a launch on 2026-11-30 whose previous front app was UniversalControl
/// ended with cmux in front after its give-back. Such an app gives way to the frontmost app that has a window, else
/// Finder. A regular app keeps the front with its menu bar wherever its windows are (another Space, full screen,
/// minimized, closed), so it always gets the keyboard back, as before.
public nonisolated struct NoActivateGiveBackTarget: Sendable {
    /// This app's process: never the replacement for a previous app that cannot stay in front.
    public let me: pid_t

    /// The target for this process, or for `me` (tests).
    public init(me: pid_t = ProcessInfo.processInfo.processIdentifier) {
        self.me = me
    }

    /// `previous` when it is a regular app (`previousIsRegular`) or owns one of `windowOwners` (the owners of the
    /// on-screen windows, front to back: ``windowOwners(in:)``), else the first of `windowOwners` that is not ``me``,
    /// else `finder`. An agent's window that is ordered out, minimized or on another Space is not on screen, so it does
    /// not keep the agent in front (review at 56c2935b).
    public func choose(previous: pid_t?, previousIsRegular: Bool, windowOwners: [pid_t], finder: pid_t?) -> pid_t? {
        if let previous, previousIsRegular || windowOwners.contains(previous) { return previous }
        return windowOwners.first { $0 != me } ?? finder
    }

    /// Whether the person chose an app while the target was looked up, so the hand-back must not take the front
    /// from it: a mouse press (a click activates what it lands on), or a Command-Tab that ended (Command held as the
    /// lookup started, released by its end). Shift, Option, Caps Lock or Fn while typing choose nothing, and a
    /// Command-Tab still on its way activates its pick when it ends, after the hand-back (review at 56c2935b).
    public func personChose(clicked: Bool, commandHeldAtStart: Bool, commandHeldAtEnd: Bool) -> Bool {
        clicked || (commandHeldAtStart && !commandHeldAtEnd)
    }

    /// Resolves the app to hand the keyboard to in place of `previous` off the main actor (the window server and
    /// LaunchServices), then calls `then` with it there. Nothing when there is no previous app, or when the person
    /// chose an app while it looked (``personChose(clicked:commandHeldAtStart:commandHeldAtEnd:)``).
    public func resolve(_ previous: NSRunningApplication?, then: @escaping @Sendable (NSRunningApplication) -> Void) {
        guard let previous else { return }
        let start = ContinuousClock.now
        let commandAtStart = commandHeld()
        DispatchQueue.global(qos: .userInitiated).async {
            let target = target(for: previous)
            let looked = (ContinuousClock.now - start).components
            let clicked = mousePressed(within: Double(looked.seconds) + Double(looked.attoseconds) * 1e-18)
            guard !personChose(clicked: clicked, commandHeldAtStart: commandAtStart, commandHeldAtEnd: commandHeld())
            else { return }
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
        // A regular app gets the keyboard back with no window-server read.
        let isRegular = previous.activationPolicy == .regular
        if isRegular { return previous }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        // A transparent or sliver window on screen (an agent's helper) is no window to give the keyboard to (review at
        // 9f037de7).
        let owners = windowOwners(in: windows)
        let desktopOwners = windows.compactMap { window -> pid_t? in
            guard let layer = window[kCGWindowLayer as String] as? Int, layer < 0 else { return nil }
            return (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        }
        // Finder draws the desktop (windows below every app's), so its owner is found there, with no process scan.
        let finder = desktopOwners.lazy.compactMap { NSRunningApplication(processIdentifier: $0) }
            .first { $0.bundleIdentifier == "com.apple.finder" }
        let chosen = choose(previous: previous.processIdentifier, previousIsRegular: isRegular, windowOwners: owners,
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

/// Whether the person pressed a mouse button within the last `seconds`, as the system's HID state records it (cmux's
/// synthetic mouse presses are delivered inside the app and do not count).
private nonisolated func mousePressed(within seconds: Double) -> Bool {
    let kinds: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    return kinds.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < seconds }
}

/// Whether the Command key is down now (the HID state's modifier flags).
private nonisolated func commandHeld() -> Bool {
    CGEventSource.flagsState(.hidSystemState).contains(.maskCommand)
}
