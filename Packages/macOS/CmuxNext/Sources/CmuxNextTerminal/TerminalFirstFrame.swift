import CmuxNextDesign
import CmuxNextWakeups
import GhosttyNextKit

/// A terminal that has shown no frame yet has no picture: one made while another tab showed and never shown itself (a
/// run of new tabs under a held key), one in a workspace not shown since launch, one whose surface was replaced while
/// hidden. Its renderer builds its cells only while it is shown, so the pane that showed it at once showed the
/// terminal's ground with no text and no cursor until the renderer's first frame, and for as long as the main thread
/// was busy with the next key.
///
/// Such a terminal says it waits for its first frame, as a chat or a page that never painted does (the App's
/// `PaneFirstPaintGated` conformance): a pane keeps the tab it showed and the window the workspace it showed until the
/// frame shows, or their hold's limit passes. It answers once a frame its renderer drew after its first contents were
/// parsed is its layer's contents (``TerminalPresents/hasShownContents``): a terminal attached only when it is first
/// shown draws its first frame before its daemon's replay is in its screen, an empty screen with a cursor, and a pane
/// that showed that frame showed it for a few refreshes before the text. The frame a display pass draws on the main
/// thread does not answer by itself, since it is the ground alone when the renderer had built no cells; it holds the
/// cells when the pass came just after the renderer built them, and then no frame of the renderer follows it, so it
/// counts once its commit is reported (``TerminalSurfaceView/hostFrameCommitted()``, a refresh or two later), if it
/// came after the contents were parsed.
///
/// A terminal with something else to show never waits: a kept picture over its surface (``TerminalFrameHold``: a
/// restored, evicted or replaced terminal) or a notice (its status label, its restart button). A notice that shows
/// while it waits ends the wait. A hide, a move to another window and a replaced surface end it as they end a wait
/// for a size (``TerminalSurfaceView/flushRevealRedraws()``). Kept outside `extension TerminalSurfaceView` and
/// `extension TerminalHostView`, as ``TerminalSurfaceReveal`` is.
@MainActor
public enum TerminalFirstFrame {
    /// Whether `host`'s terminal has shown no frame yet and nothing stands in for it.
    public static func awaits(_ host: TerminalHostView) -> Bool {
        guard let view = host.current, lacksFrame(view) else { return false }
        return !showsNotice(host)
    }

    /// Nothing of `view` shows: no frame of its renderer, no main-thread frame whose commit was reported, no kept picture.
    static func lacksFrame(_ view: TerminalSurfaceView) -> Bool {
        guard view.surface != nil, !view.frameOwnership.firstFrameReported else { return false }
        return !view.bridge.takeUnretainedValue().presents.hasShownContents && view.session?.frameHold.isHolding != true
    }

    /// Read last: the label is built the first time it is asked for.
    static func showsNotice(_ host: TerminalHostView) -> Bool {
        host.restartButtonTitle != nil || host.statusText != nil
    }

    /// `host`'s reveal waits for its terminal's first frame from now: what was just asked of the surface
    /// (``TerminalSurfaceView/whenRedrawn(_:)``) goes on once that frame shows, each present looking again from the main thread.
    static func watch(_ host: TerminalHostView) {
        guard let view = host.current, awaits(host) else { return }
        view.frameOwnership.firstFrameWaits = true
        view.bridge.takeUnretainedValue().presents.setOnPresent { [weak view] in
            MainDelivery().later { view?.resolveRevealRedraws() }
        }
    }

    /// Whether what waits on `view` (``TerminalSurfaceView/resolveRevealRedraws()``) still waits for its first frame.
    static func holds(_ view: TerminalSurfaceView) -> Bool {
        view.frameOwnership.firstFrameWaits && lacksFrame(view)
    }

    /// The commit that showed a frame of `view` is done (``TerminalFramePresenter`` reports it one refresh after the frame
    /// showed): the terminal shows a frame, whichever thread drew it.
    static func commitReported(_ view: TerminalSurfaceView) {
        guard !view.frameOwnership.firstFrameReported, view.bridge.takeUnretainedValue().presents.presentedSinceContents else { return }
        view.frameOwnership.firstFrameReported = true
        view.resolveRevealRedraws()
    }

    /// `view`'s session queued contents on its lane (``TerminalSession``'s replay, snapshot or output). The first time:
    /// once the lane parsed them, only a frame drawn after that holds them. A surface that draws now may have a frame
    /// of the screen before the parse in flight: it does not count, and the surface is asked for one more frame.
    static func contentsQueued(on view: TerminalSurfaceView) {
        let presents = view.bridge.takeUnretainedValue().presents
        guard let lane = view.lane, presents.queueFirstContents() else { return }
        let draws = WindowDrawPolicy.inputs(for: view, suspended: view.isRenderingSuspended).draws
        lane.perform { _ in
            presents.contentsParsed(inFlight: draws ? 1 : 0)
            guard draws else { return }
            MainDelivery().later { [weak view] in if let surface = view?.surface { ghostty_surface_refresh(surface) } }
        }
    }

    /// `host`'s label or restart button showed or went: a terminal that shows a notice waits for no first frame.
    static func noticeChanged(_ host: TerminalHostView?) {
        guard let host, let view = host.current, view.frameOwnership.firstFrameWaits, showsNotice(host) else { return }
        view.frameOwnership.firstFrameWaits = false
        view.resolveRevealRedraws()
    }
}
