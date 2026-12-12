import AppKit
import Testing

extension Trait where Self == ConditionTrait {
    /// The docked frame is computed against the primary display (`HelperDragPanel.dockedFrame` is nil without one):
    /// a headless fleet step (no window server display) skips the tests that compare it.
    nonisolated static var hasDisplay: Self {
        .enabled("needs a display: the docked frame is computed against it") { await MainActor.run { !NSScreen.screens.isEmpty } }
    }
}
