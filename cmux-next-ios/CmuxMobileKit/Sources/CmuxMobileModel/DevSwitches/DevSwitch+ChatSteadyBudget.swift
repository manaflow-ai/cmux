import Foundation

extension DevSwitch {
    /// How the steady list's off-screen measuring (SwiftUI rows) keeps to its share of a frame while the
    /// list scrolls. `after`: a frame measures at least one row and stops once the share is spent, so one
    /// slow row costs a whole frame. `before`: while scrolling, a row that the last measures say would run
    /// the frame past its share waits for a frame with room (for at most 8 frames in a row).
    public static let chatSteadyBudget = DevSwitch("chat.steadybudget", title: "Chat Steady Measuring Budget", default: "after", [
        "after": "After (at least one row per frame)", "before": "Before (a row that will not fit waits)",
    ])
}
