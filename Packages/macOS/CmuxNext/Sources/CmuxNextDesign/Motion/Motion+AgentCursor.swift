public import AppKit
public import Foundation
public import CmuxNextDesignTokens

extension MotionGate {
    /// The animation speed the shared agent cursor (`AgentCursorKite`) plays at in `window`: its
    /// glides, ripples and chips take their Computer Use durations divided by this. Nil when
    /// movement does not animate (this gate's category or the master switch off, Reduce Motion,
    /// speed off, a live resize of `window`): the cursor then moves at once and draws no pulse.
    ///
    /// - Parameter window: The window that shows the cursor.
    /// - Returns: The speed (1 is the default), or nil to apply every change at once.
    @MainActor public func agentCursorSpeed(in window: NSWindow?) -> Double? {
        let current = self.policy(in: window)
        guard current.animatesMovement else { return nil }
        let second = current.scaled(1)
        return second > 0 ? 1 / second : nil
    }

    /// The speed one agent-cursor glide whose plan takes `natural` seconds plays at in `window`:
    /// ``MotionTunables/agentCursorGlideScale`` of its time, at most
    /// ``MotionTunables/agentCursorGlideMax``, scaled by `ui.animationSpeed`. A streamed human path
    /// (`realTime`) keeps its own pace, scaled by `ui.animationSpeed` only. Nil when movement does
    /// not animate: the cursor then moves at once.
    ///
    /// - Parameters:
    ///   - natural: The plan's own duration, in seconds.
    ///   - realTime: The plan follows a person's pointer sample by sample.
    ///   - window: The window that shows the cursor.
    /// - Returns: The speed to play the plan at (its duration divided by the time it plays), or nil.
    @MainActor public func agentCursorGlideSpeed(_ natural: TimeInterval, realTime: Bool, in window: NSWindow?) -> Double? {
        let current = self.policy(in: window)
        guard current.animatesMovement, natural > 0 else { return nil }
        let share = realTime ? natural : min(natural * MotionTunables.agentCursorGlideScale.value,
                                             MotionTunables.agentCursorGlideMax.value)
        let played = current.scaled(share)
        return played > 0 ? natural / played : nil
    }
}
