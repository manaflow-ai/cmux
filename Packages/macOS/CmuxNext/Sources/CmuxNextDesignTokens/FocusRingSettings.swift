public import CoreGraphics

/// How a pane's attention mark is drawn (`notifications.attention.*` in cmux.json).
public nonisolated enum FocusRingStyle: String, Hashable, Sendable, CaseIterable {
    /// A stroke on the pane's rounded content rect.
    case ring
    /// A soft glow inside the content rect's edge.
    case glow
    case none
}
