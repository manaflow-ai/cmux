/// Follows one lock, sleep or session-switch episode so a window that macOS
/// moved to another display in the meantime can be put back afterwards.
///
/// The connected displays often stay the same across a screen lock, so the
/// display configuration signature never changes and the per-configuration
/// frame restore never runs. A window that macOS moved to the built-in
/// display then stays there, and the next frame capture remembers the wrong
/// display for good.
///
/// This value pins the signature when the session goes inactive and answers
/// two questions for the app: whether a window frame may be remembered right
/// now (``blocksFrameCapture``), and whether windows may be put back on their
/// remembered display under an unchanged signature (``allowsRestore(for:)``).
///
/// A recovery does not wait for the user indefinitely. It ends on the first
/// of: the user moving a window (``finish()``), a spent restore budget
/// (``recordRestore()``), or ``recoveryWindow`` passing since the session
/// came back (``expire(at:)``).
///
/// ```swift
/// var recovery = InactiveDisplayRecovery()
/// recovery.sessionBecameInactive(signature: "built-in|external")  // screen locked
/// recovery.sessionBecameActive(at: .now)                          // screen unlocked
/// if recovery.allowsRestore(for: "built-in|external") {
///     // put back the windows that left their display, then:
///     recovery.recordRestore()
/// }
/// recovery.finish()                                               // user drags a window
/// ```
public struct InactiveDisplayRecovery: Sendable, Equatable {
    /// Where the current episode stands.
    public enum Phase: Sendable, Equatable {
        /// No episode is open; frames are captured and restored as usual.
        case idle
        /// The session is locked, asleep or switched out.
        ///
        /// `signature` is the display configuration the windows were arranged
        /// for when the episode began, or `nil` when it had no stable identity.
        case inactive(signature: String?)
        /// The session is back and windows may still be put back.
        ///
        /// `restoresRemaining` counts the passes that may still move a window
        /// before the episode ends on its own.
        case recovering(signature: String?, restoresRemaining: Int)
    }

    /// The phase of the current episode.
    public private(set) var phase: Phase = .idle {
        didSet {
            if !isRecovering { recoveryDeadline = nil }
        }
    }

    /// When the open recovery ends on its own; `nil` outside a recovery.
    private var recoveryDeadline: ContinuousClock.Instant?

    /// How many restoring passes one return to the session may spend.
    ///
    /// The bound keeps the app from trading moves forever with a window
    /// manager that wants the window somewhere else.
    public let restoreLimit: Int

    /// How long after the return to the session windows may still be put
    /// back.
    ///
    /// Past it, a window that changes display was moved by the user, a
    /// script or a window manager, even if no input reached the app.
    public let recoveryWindow: Duration

    /// Creates a recovery tracker with no open episode.
    ///
    /// - Parameters:
    ///   - restoreLimit: Restoring passes allowed per return to the session.
    ///     The default allows one retry, for a window macOS moves once more
    ///     after the first pass.
    ///   - recoveryWindow: How long a recovery stays open after the session
    ///     comes back.
    public init(restoreLimit: Int = 2, recoveryWindow: Duration = .seconds(10)) {
        self.restoreLimit = max(restoreLimit, 1)
        self.recoveryWindow = recoveryWindow
    }

    /// Whether window frames must not be remembered right now.
    ///
    /// True from the moment the session goes inactive until the episode ends:
    /// a frame seen in between may be where macOS put the window, not where
    /// the user did.
    public var blocksFrameCapture: Bool {
        phase != .idle
    }

    /// Whether the session is back and windows may still be put back.
    public var isRecovering: Bool {
        if case .recovering = phase { return true }
        return false
    }

    /// Opens an episode when the screen locks, the displays or the Mac go to
    /// sleep, or the session is switched out.
    ///
    /// - Parameter signature: The display configuration the windows are
    ///   arranged for, or `nil` when it has no stable identity.
    /// - Returns: `true` only for the call that opens the episode. Later
    ///   calls keep the first signature, including a lock that follows an
    ///   unlock before the recovery ended.
    @discardableResult
    public mutating func sessionBecameInactive(signature: String?) -> Bool {
        switch phase {
        case .idle:
            phase = .inactive(signature: signature)
            return true
        case .inactive:
            return false
        case .recovering(let pinned, _):
            phase = .inactive(signature: pinned)
            return false
        }
    }

    /// Opens the recovery once the session is active and unlocked again.
    ///
    /// Every call refills the restore budget and restarts the recovery
    /// window: an unlock is often followed by the displays waking, and macOS
    /// can move a window on either. A call after the window has passed does
    /// not reopen the recovery.
    ///
    /// - Parameter now: The current time.
    /// - Returns: Whether an episode is open, so a restoring pass is worth
    ///   scheduling.
    @discardableResult
    public mutating func sessionBecameActive(at now: ContinuousClock.Instant) -> Bool {
        expire(at: now)
        switch phase {
        case .idle:
            return false
        case .inactive(let pinned), .recovering(let pinned, _):
            phase = .recovering(signature: pinned, restoresRemaining: restoreLimit)
            recoveryDeadline = now.advanced(by: recoveryWindow)
            return true
        }
    }

    /// Ends a recovery whose window has passed.
    ///
    /// A locked or sleeping session never expires: only the time since the
    /// session came back counts.
    ///
    /// - Parameter now: The current time.
    /// - Returns: Whether this call ended the episode.
    @discardableResult
    public mutating func expire(at now: ContinuousClock.Instant) -> Bool {
        guard isRecovering, let recoveryDeadline, now >= recoveryDeadline else { return false }
        phase = .idle
        return true
    }

    /// Whether windows may be put back on their remembered display while the
    /// display configuration is `signature`.
    ///
    /// Under any other signature the displays themselves changed, which the
    /// configuration-change restore owns. The episode stays open, so a slow
    /// external display that returns later is still covered.
    ///
    /// - Parameter signature: The current display configuration signature.
    /// - Returns: `true` only while recovering under the signature the
    ///   episode began with.
    public func allowsRestore(for signature: String) -> Bool {
        guard case .recovering(let pinned, _) = phase else { return false }
        return pinned == signature
    }

    /// Records a pass that put at least one window back, and ends the episode
    /// once the restore budget is spent.
    public mutating func recordRestore() {
        guard case .recovering(let pinned, let remaining) = phase else { return }
        phase = remaining > 1
            ? .recovering(signature: pinned, restoresRemaining: remaining - 1)
            : .idle
    }

    /// Ends the episode, for example when the user moves a window themselves.
    public mutating func finish() {
        phase = .idle
    }
}
