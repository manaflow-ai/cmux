#if os(iOS)
@preconcurrency import CmuxMetalListCore
import QuartzCore

/// A group header's press fill as the UIKit list's button (`.cmuxPressFill`) shows it: on at once under the finger, and
/// after the release faded on SwiftUI's default 0.5 s spring, as the fold starts. Fitted to the UIKit list's fold and
/// unfold in the parity run's video (69ac7ef7): the fade's response 0.45 to 0.51 s, no bounce; for a quick tap the fill
/// is full in the fold's first frame and fades from the next. The Metal list showed no fill for a quick tap (its press
/// shows after `minimumPressDuration`) and cleared a held one at once.
extension WorkspacesMetalController {
    /// The header's fill primitive (`WorkspacesMetalPresenter`), which fades out on its own curve (`motion`).
    nonisolated static let pressFillTag: ListTag = "pressFill"
    nonisolated static let pressFillFade = ListCurve.spring(ListSpring(response: 0.5, dampingFraction: 1))

    /// A tap on a group header that ended before its press showed: the fill shows in the next frame, the fold's first.
    func showTapPress(_ id: String) {
        guard let list, pressedID != id else { return }
        if let last = lastPressEnd, last.id == id, CACurrentMediaTime() - last.at < 0.5 { return }
        pressedID = id
        list.engine.setPressed(id)
        list.setNeedsRedraw()
        releasesTapPress = true
    }

    /// After a frame is drawn: a tap's fill, now on screen, is let go to fade.
    func releaseTapPress() {
        guard releasesTapPress else { return }
        releasesTapPress = false
        clearPress()
    }
}
#endif
