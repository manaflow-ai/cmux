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
}
