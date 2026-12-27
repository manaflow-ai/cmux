// A drop's rows move in the commit its preview starts to fly in.
#if os(iOS)
import CmuxMetalListCore
import UIKit

/// At a drop the system takes its drag card away and shows its drop preview a refresh later. The list moved its rows
/// and cleared the dropped row's new slot as the drop was performed, so for that refresh the slot showed empty, with no
/// card (within-group at fd79f5a4, fin23: a 135 px blank 36 ms after the drop; the UIKit list shows the same blank in
/// some runs). From the drop until the drop preview starts to fly, the list keeps the frame it shows (the drag's: its
/// rows still, the lifted row's slot dimmed); the moved rows are drawn in the commit the preview starts in. The hold
/// ends at the drop animator's start, when no preview flies to the list (`previewForDropping` nil), at the drop's
/// conclusion, or with a drag that ended without a drop: a delegate call, never a timer.
extension MetalListView {
    /// Lets the list draw again after a drop, drawing in this commit.
    func endDropFrameHold() {
        guard holdsFrameForDrop else { return }
        holdsFrameForDrop = false
        if !drawWithCommit() { setNeedsRedraw() }
    }
}
#endif
