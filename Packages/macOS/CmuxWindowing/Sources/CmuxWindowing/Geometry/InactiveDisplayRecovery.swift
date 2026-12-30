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
/// ```swift
/// var recovery = InactiveDisplayRecovery()
/// recovery.sessionBecameInactive(signature: "built-in|external")  // screen locked
/// recovery.sessionBecameActive()                                  // screen unlocked
/// if recovery.allowsRestore(for: "built-in|external") {
///     // put back the windows that left their display, then:
///     recovery.recordRestore()
/// }
/// recovery.finish()                                               // first key or click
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
    public private(set) var phase: Phase = .idle

    /// How many restoring passes one return to the session may spend.
    ///
    /// The bound keeps the app from trading moves forever with a window
    /// manager that wants the window somewhere else.
    public let restoreLimit: Int

    /// Creates a recovery tracker with no open episode.
    ///
    /// - Parameter restoreLimit: Restoring passes allowed per return to the
    ///   session. The default allows one retry, for a window macOS moves once
    ///   more after the first pass.
    public init(restoreLimit: Int = 2) {
        self.restoreLimit = max(restoreLimit, 1)
    }

    /// Whether window frames must not be remembered right now.
    public var blocksFrameCapture: Bool {
        false
    }

    /// Whether the session is back and windows may still be put back.
    public var isRecovering: Bool {
        false
    }

    /// Opens an episode when the screen locks, the displays or the Mac go to
    /// sleep, or the session is switched out.
    ///
    /// - Parameter signature: The display configuration the windows are
    ///   arranged for, or `nil` when it has no stable identity.
    /// - Returns: `true` only for the call that opens the episode.
    @discardableResult
    public mutating func sessionBecameInactive(signature: String?) -> Bool {
        false
    }

    /// Opens the recovery once the session is active and unlocked again.
    ///
    /// - Returns: Whether an episode is open.
    @discardableResult
    public mutating func sessionBecameActive() -> Bool {
        false
    }

    /// Whether windows may be put back on their remembered display while the
    /// display configuration is `signature`.
    ///
    /// - Parameter signature: The current display configuration signature.
    /// - Returns: `true` only while recovering under the signature the
    ///   episode began with.
    public func allowsRestore(for signature: String) -> Bool {
        false
    }

    /// Records a pass that put at least one window back.
    public mutating func recordRestore() {}

    /// Ends the episode, for example on the user's first key press or click.
    public mutating func finish() {}
}
