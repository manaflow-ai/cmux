public import AppKit
public import CmuxNextCompat

/// Pauses chrome-token observation tasks while a view's workspace is parked off screen and
/// checks `DesignSettings.shared.chromeTokenEpoch` on unpark so density/token changes do zero
/// work on parked workspaces and sync once non-animated when unparked.
@MainActor
public final class ChromeTokenPauseGate {
    private var tasks: [OwnedTask] = []
    private var pausedEpoch: UInt64?

    public init() {}

    public var isPaused: Bool { pausedEpoch != nil }

    public func start(_ make: () -> [OwnedTask]) {
        guard pausedEpoch == nil, tasks.isEmpty else { return }
        tasks = make()
    }

    public func stop() { tasks.removeAll() }

    public func setPaused(_ paused: Bool, onResumeChanged: () -> Void, start make: () -> [OwnedTask]) {
        if paused {
            guard pausedEpoch == nil else { return }
            pausedEpoch = DesignSettings.shared.chromeTokenEpoch
            tasks.removeAll()
        } else if let epoch = pausedEpoch {
            pausedEpoch = nil
            if epoch != DesignSettings.shared.chromeTokenEpoch { onResumeChanged() }
            tasks = make()
        }
    }

    nonisolated deinit {}
}

/// Defers theme/scale work while a webview/pane is hidden or detached and flushes dirty bits on `viewDidUnhide()`.
@MainActor
public struct HiddenChromeDeferral {
    private var dirty: UInt8 = 0

    public init() {}

    public mutating func runOrDefer(in view: NSView, bit: UInt8, _ action: () -> Void) {
        if view.window == nil || view.isHiddenOrHasHiddenAncestor {
            dirty |= bit
        } else {
            action()
        }
    }

    public mutating func flush(bit: UInt8, _ action: () -> Void) {
        guard (dirty & bit) != 0 else { return }
        dirty &= ~bit
        action()
    }
}
