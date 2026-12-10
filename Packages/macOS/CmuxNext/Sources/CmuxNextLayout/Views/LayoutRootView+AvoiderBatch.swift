import AppKit
import CmuxNextDesign

/// The layout's frames and model syncs re-check the window's traffic-light avoiders once each. Every pane that moves
/// in them tells its content, which may ask the window to re-check every avoider (`WindowControlsAvoiders.refresh`):
/// batched, a frame that moves N panes re-checks each avoider once, at its end, in the same turn (RESIZE VIDEOS F1).
extension LayoutRootView {
    /// One display frame of the layout (``advanceFrameBatched(_:)``), its avoider re-checks batched. A frame that writes
    /// a divider drag's newest pointer is that drag's step (`ResizeStepTimes`): this tick, then the layout and commit of
    /// its turn. A frame of a spring with no drag or pan on (a split, a close, a zoom, a released drag landing) is a
    /// spring step, named by what started it (``springCause``).
    func advanceFrame(_ dt: Double) -> Bool {
        let step = ResizeStepTimes.beginStep(.divider, if: screenViews.values.contains { $0.activeDrag?.waiting == true })
            ?? ResizeStepTimes.beginStep(.spring, if: isLayoutInMotion && !screenViews.values.contains { $0.activeDrag != nil || $0.userMotionActive },
                                         cause: springCause)
        defer { ResizeStepTimes.recordLive("tick", since: step) }
        return WindowControlsAvoiders.batching(in: window) { advanceFrameBatched(dt) }
    }

    /// A model change (``syncBatched(_:)``), its avoider re-checks batched as in a frame. A probe reads its time.
    func sync(_ snapshot: Snapshot) {
        WindowControlsAvoiders.batching(in: window) { MotionTrace.measure("layout.sync") { syncBatched(snapshot) } }
    }
}
