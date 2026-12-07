import AppKit
import CmuxNextDesign

/// What a probe reads of a camera in the pass that shows an act (``cameraMoves(on:)``).
extension PaneCommitMotion {
    /// A camera of `screen` moves in this pass: the strip's (a new column revealed past the screen's edge) or a row
    /// column's (a new row revealed under rows that overflow). A user's scroll gesture owns the strip's camera.
    static func cameraMoves(on screen: ScreenContentView) -> Bool {
        (!screen.isUserScrolling && screen.scroll.value != screen.scroll.target) || screen.rowsMoving
    }
}
