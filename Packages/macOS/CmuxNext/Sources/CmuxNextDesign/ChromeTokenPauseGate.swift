public import AppKit
public import CmuxNextCompat
import CmuxNextDesignTokens

/// Pauses chrome-token observation tasks while a view's workspace is parked off screen and
/// checks `DesignSettings.shared.chromeTokenEpoch` and `TunableStore.shared.untrackedRevision`
/// on unpark so density/token/tunable changes do zero work on parked workspaces and sync once
/// non-animated when unparked.
@MainActor
public final class ChromeTokenPauseGate {
    private var tasks: [OwnedTask] = []
    private var factory: (() -> [OwnedTask])?
    private var pausedStamp: (chrome: UInt64, tunables: Int)?

    public init() {}

    public var isPaused: Bool { pausedStamp != nil }

    private static func currentStamp() -> (chrome: UInt64, tunables: Int) {
        (DesignSettings.shared.chromeTokenEpoch, TunableStore.shared.untrackedRevision)
    }

    /// Starts one primed `ObservationStream.current` task so no redundant initial tick fires.
    public static func watch<Value: Sendable>(
        _ read: @escaping @MainActor @Sendable () -> Value,
        onChange: @escaping @MainActor @Sendable (Value) -> Void
    ) -> OwnedTask {
        let (_, later) = ObservationStream.current(read)
        return Task { for await value in later { onChange(value) } }.owned()
    }

    public func start(_ make: @escaping () -> [OwnedTask]) {
        factory = make
        guard pausedStamp == nil, tasks.isEmpty else { return }
        tasks = make()
    }

    public func stop() { tasks.removeAll() }

    public func setPaused(_ paused: Bool, onResumeChanged: () -> Void) {
        setPaused(paused, onResumeChanged: onResumeChanged, start: { factory?() ?? [] })
    }

    public func setPaused(_ paused: Bool, onResumeChanged: () -> Void, start make: () -> [OwnedTask]) {
        if paused {
            guard pausedStamp == nil else { return }
            pausedStamp = Self.currentStamp()
            tasks.removeAll()
        } else if let stamp = pausedStamp {
            pausedStamp = nil
            let now = Self.currentStamp()
            if stamp.chrome != now.chrome || stamp.tunables != now.tunables { onResumeChanged() }
            tasks = make()
        }
    }

    nonisolated deinit {}
}

/// Defers theme/scale work while a webview/pane is hidden (`isHiddenOrHasHiddenAncestor`)
/// and flushes dirty bits when shown again.
@MainActor
public struct HiddenChromeDeferral {
    private var dirty: UInt8 = 0

    public init() {}

    public mutating func runOrDefer(in view: NSView, bit: UInt8, _ action: () -> Void) {
        if view.isHiddenOrHasHiddenAncestor {
            dirty |= bit
        } else {
            action()
        }
    }

    public mutating func clear(bit: UInt8) { dirty &= ~bit }

    public mutating func flush(bit: UInt8, _ action: () -> Void) {
        guard (dirty & bit) != 0 else { return }
        dirty &= ~bit
        action()
    }
}
