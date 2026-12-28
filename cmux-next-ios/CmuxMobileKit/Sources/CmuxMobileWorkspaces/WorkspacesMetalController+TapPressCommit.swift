// A quick tap's header fill reaches the screen in a commit of its own, ahead of the fold the tap asks for.
#if os(iOS)
@preconcurrency import CmuxMetalList
import QuartzCore

/// The UIKit list's header button commits its fill in the tap's turn and the render server shows it at the next
/// refresh; the group's count follows a frame later and its rows move from the frame after (the fold clip in the
/// parity runs at 0c4e02c7 and before). The Metal list marked the fill for the display link, and the fold's store write
/// ran in the same turn (22 ms in the fold probe at 19d9594d): the fill drew at the next tick, presented with that
/// tick's commit, and showed with the count and the moving rows, 52 to 72 ms after the touch-up where the UIKit fill
/// showed 9 to 70 ms after it (f1, f2, f3, p1d and f4). The fill is now drawn at once and its commit flushed before the
/// tap's action writes the fold; the fold's frame comes at the next tick, as before.
extension WorkspacesMetalController {
    func showsTapPressNow(on list: MetalListView) {
        // `drawWithCommit` presents in this turn's transaction; the flush sends it now, not after the fold's write.
        guard list.drawWithCommit(waitsForDrawable: false) else { return }
        CATransaction.flush()
    }
}
#endif
