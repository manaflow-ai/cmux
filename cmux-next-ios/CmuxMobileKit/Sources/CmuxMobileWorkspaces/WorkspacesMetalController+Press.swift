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

    /// How long a tap's fill waits for a fold before it fades anyway (a tap that folds nothing). Longer than the data
    /// path takes to fold: the UIKit list's unfold came 400 ms after its fill in the parity run at 5965d27a, and a
    /// 250 ms wait let the Metal fill go before the fold, half faded in the fold's first frame (237 where the UIKit
    /// list's read 221 on the 253 page).
    nonisolated static let tapPressWait: Duration = .seconds(1)

    /// Shows the press fill on `id` (nil: lets it go, fading). The engine's clock is moved to now first: it stands at
    /// the last frame drawn, and an idle list's fade started there was already part done when the next frame came.
    func showPress(_ id: String?) {
        guard let list else { return }
        list.engine.advance(to: CACurrentMediaTime())
        list.engine.setPressed(id)
        list.setNeedsRedraw()
    }

    /// A tap on a group header that ended before its press showed: the fill is drawn in the tap's own turn, in a commit
    /// of its own, and holds until the fold is drawn (`showsTapPressNow`).
    func showTapPress(_ id: String) {
        guard let list, pressedID != id else { return }
        if let last = lastPressEnd, last.id == id, CACurrentMediaTime() - last.at < 0.5 { return }
        pressedID = id
        showPress(id)
        tapPress.releases = true
        tapPress.applies = applyCount
        tapPress.foldFrames = 0
        // A deadline, not a sync: a tap whose fold never comes still lets its fill go.
        let wait = tapPress.deadline
        tapPress.task = Task(priority: .userInitiated) { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, self.tapPress.releases, self.pressedID == id else { return }
            self.tapPress.releases = false
            self.clearPress()
        }
        showsTapPressNow(on: list)
    }

    /// After a frame is drawn: once the fold's second frame is drawn (the first after an apply made after the tap shows
    /// the fold at its start, `MetalListView.firstFrameTime`), the tap's fill is let go and fades from the next frame, a
    /// frame after the rows began to move, as the UIKit list's header (its fill's fade starts 14 to 25 ms after its rows
    /// move in the fold clip at 08fbbd85; the Metal fill let go before the fold's apply and faded ahead of the rows: 0.33
    /// faded at half the fold where the UIKit list's was 0.15). The second frame is asked for: a fold without motion
    /// draws one frame.
    func releaseTapPress() {
        guard tapPress.releases, applyCount > tapPress.applies else { return }
        tapPress.foldFrames += 1
        guard tapPress.foldFrames >= 2 else {
            list?.setNeedsRedraw()
            return
        }
        tapPress.releases = false
        clearPress()
    }
}

/// A tap's press fill, to let go once its fold is drawn: counted from the applies made before the tap, or at its
/// deadline when no fold comes.
struct WorkspacesMetalTapPress {
    var releases = false
    var applies = 0
    /// Frames drawn since the fold's apply (`WorkspacesMetalController.releaseTapPress`).
    var foldFrames = 0
    /// How long the fill waits for its fold (`WorkspacesMetalController.tapPressWait`); tests set their own.
    var deadline: Duration = WorkspacesMetalController.tapPressWait
    /// The newest deadline task: tests await it rather than sleep past it.
    var task: Task<Void, Never>?
}
#endif
