public import AppKit
import CmuxNextPages
import CmuxNextWakeups
import Foundation

/// The frame a painted New Tab page owes its pane (``AgentPaneView/oweNewTabFrame()``).
public struct AgentPaneNewTabOwedFrame {
    /// Counts the contexts owed for, so the frame of an earlier one does not pay for a later one.
    var serial: UInt64 = 0
    var owed = false
    /// Whether the active owed-frame wait is still waiting on the page's folder trust read.
    var awaitsTrust = false
    /// How long a page that never answers keeps its debt. Shorter than the bound of the move that waits for it
    /// (``AgentPaneView/placeMovedChromiumPage(requiringFrame:moved:)``), so the debt ends first and the move
    /// shows the page.
    var limit: Duration = .seconds(2)
    /// Ends the debt at ``limit``; the payment cancels it, whatever pays.
    var deadline: DemandTimer?
    /// When the active debt began (the journal's `ms`).
    var began = ContinuousClock.now
    /// The page's word that its folder's trust question is in place; a test's own instead of the page's.
    var trustRead: ((@escaping () -> Void) -> Void)?
    /// Runs once the owed frame is paid so a WebKit move cover waits for the new screen before revealing.
    var onPaid: (@MainActor () -> Void)?

    mutating func takePaid() -> (@MainActor () -> Void)? {
        let paid = onPaid
        onPaid = nil
        return paid
    }

    /// Starts an owed-frame wait on `view`. When `folderChanged` is false (e.g. a Cmd-D split adopting only
    /// a chat's `startAs` in the same folder), skips `afterTrustRead` and waits one frame instead of two;
    /// when `keepsRememberedFrame` is true, keeps `redraw`'s remembered cover picture.
    @MainActor
    static func owe(on view: AgentPaneView, folderChanged: Bool, keepsRememberedFrame: Bool) {
        let needsTrust = folderChanged || (view.model.newTabOwedFrame.owed && view.model.newTabOwedFrame.awaitsTrust)
        let serial = view.model.newTabOwedFrame.serial &+ 1
        (view.model.newTabOwedFrame.serial, view.model.newTabOwedFrame.owed, view.model.newTabOwedFrame.awaitsTrust) = (serial, true, needsTrust)
        if !keepsRememberedFrame { view.redraw.forgetRememberedFrame() }
        let limit = DemandTimer(owner: "newTab.owedFrame.limit")
        view.model.newTabOwedFrame.deadline?.cancel()
        (view.model.newTabOwedFrame.deadline, view.model.newTabOwedFrame.began) = (limit, .now)
        limit.schedule(after: view.model.newTabOwedFrame.limit) { @MainActor [weak view] in
            view?.payNewTabFrame(serial, by: "limit")
        }
        guard needsTrust else {
            view.redraw.afterNextFrame { [weak view] in
                view?.payNewTabFrame(serial, by: "frame")
            }
            return
        }
        var waits = 2
        let next = { [weak view] in
            waits -= 1
            guard waits == 0, let view else { return }
            view.redraw.afterNextFrame { [weak view] in
                view?.payNewTabFrame(serial, by: "frame")
            }
        }
        view.redraw.afterNextFrame(next)
        view.afterTrustRead { [weak view] in
            if view?.model.newTabOwedFrame.serial == serial { view?.model.newTabOwedFrame.awaitsTrust = false }
            next()
        }
    }

    /// The tab `view` shows in takes the daemon's id (Cmd-N's stand-in becomes the daemon's tab), and the daemon's
    /// pane takes the page from the stand-in's. A page the person sees already owes that pane no frame: held out of it
    /// for the debt, the composer showed for 0.3 s, went for up to the debt's limit, then came back (the recording of
    /// 2027-01-01). A page that is not on screen yet, or whose window nobody sees (covered, minimized, another Space),
    /// keeps its debt, and its move its cover. `unseen`: a test's own answer.
    @MainActor
    public static func shownTabTookDaemonID(_ view: AgentPaneView, unseen: ((AgentPaneView) -> Bool)? = nil) {
        guard view.owesNewTabFrame, view.isShownToPerson, !(unseen?(view) ?? AgentPaneFramePacer.nobodySees(view)), !view.holdsPageAway, view.pageContent.alphaValue > 0,
              view.isOpaqueUpToItsWindow, !(view.superview is PageOffscreenParking) else { return }
        view.payNewTabFrame(view.model.newTabOwedFrame.serial, by: "shown")
    }

    /// Keeps `view`'s page clear until its next presentation frame (or owed screen frame + presentation frame),
    /// running `revealMovedPage()` and `drawn()` atomically once on either frame or `limit`.
    @MainActor
    static func hideMovedPage(on view: AgentPaneView, limit: Duration, overPicture: Bool, requiringFrame: Bool, until drawn: @escaping () -> Void) {
        view.pageContent.alphaValue = 0
        if overPicture { view.ground.isHidden = true }
        let deadline = DemandTimer(owner: "newTab.moveCover.deadline")
        var finished = false
        let finish: @MainActor () -> Void = { [weak view] in
            guard !finished else { return }
            finished = true
            deadline.cancel()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view?.revealMovedPage()
            drawn()
            CATransaction.commit()
        }
        deadline.schedule(after: limit) { @MainActor in
            withExtendedLifetime(deadline) {}
            finish()
        }
        let waitNextFrame: @MainActor () -> Void = { [weak view] in
            guard !finished else { return }
            guard let view else { return finish() }
            view.redraw.afterNextFrame(finish)
        }
        if requiringFrame, view.owesNewTabFrame {
            let previous = view.model.newTabOwedFrame.onPaid
            view.model.newTabOwedFrame.onPaid = { previous?(); waitNextFrame() }
        } else {
            waitNextFrame()
        }
    }
}

/// A New Tab page out of sight keeps the frame it drew last and draws no other until something waits for one
/// (`PageAwayDrawing`). Given another folder's context there, it took the context and kept the old frame: in the pane
/// it moved into it stood as the screen before for some refreshes, then drew its own, and its folder's trust question
/// came a read later and pushed the composer down by its height.
///
/// So a painted page that takes a context of another screen owes a frame. It is asked for it where it waits, as it
/// takes the context, and a move into a pane before it drew keeps the page out of the pane until then: the pane's
/// picture or ground stands (``coverMove(in:size:limit:mark:)``). The frame that pays is one drawn after the page
/// said that its folder's trust question is in place (`window.cmuxAcpmuxTrustRead`, webviews `useFolderTrustAsk.ts`):
/// the page draws that question from the folder's kept answer in the render that takes the context, and reads a
/// folder it has no answer for first.
extension AgentPaneView {
    /// Whether the page took another screen's context and has not drawn it since.
    public var owesNewTabFrame: Bool { model.newTabOwedFrame.owed }

    /// Whether this painted page goes into `pane` by the move's cover (``coverMove(in:size:limit:mark:)``): a parked
    /// one, and one that owes its frame and comes from another place (a page view taken from a tab that no pane
    /// shows). Never the page that lies in `pane` already, never one that has not painted: its loading state and the
    /// picture of its last page cover that one.
    public func arrivesByMove(into pane: NSView) -> Bool {
        guard model.hasPainted else { return false }
        return superview is PageOffscreenParking || (owesNewTabFrame && !isDescendant(of: pane))
    }

    /// The page took a context that draws another screen (a key's adoption, the spare pool's prepare) and counts as
    /// painted: it owes the frame of that screen, and its remembered picture, the screen before, goes.
    ///
    /// Two frames are waited for. A wait asked while another is on the way is answered with that one's frame, which
    /// can be the screen before; the second is asked once the first came and the page said its trust question is in
    /// place, so it is a frame of the screen as it stays. A page that never answers pays at the limit
    /// (``AgentPaneNewTabOwedFrame/limit``), written as `by=limit` in the journal.
    ///
    /// Not covered: a page that changes what it draws by itself later (a trust answer made in another window, a clock).
    func oweNewTabFrame(folderChanged: Bool = true, keepsRememberedFrame: Bool = false) {
        AgentPaneNewTabOwedFrame.owe(on: self, folderChanged: folderChanged, keepsRememberedFrame: keepsRememberedFrame)
    }

    /// The debt of context `serial` is paid: a move that kept the page out of its pane for it goes on
    /// (``owedFrameDrew()``). Nothing for a context another one followed, or one paid already.
    fileprivate func payNewTabFrame(_ serial: UInt64, by how: String) {
        guard model.newTabOwedFrame.serial == serial, model.newTabOwedFrame.owed else { return }
        (model.newTabOwedFrame.owed, model.newTabOwedFrame.awaitsTrust) = (false, false)
        model.newTabOwedFrame.deadline?.cancel()
        model.newTabOwedFrame.deadline = nil
        PagePictureJournal.note("new-tab owed-frame end by=\(how) ms=\(Int(AgentPaneSpareOpening.milliseconds(since: model.newTabOwedFrame.began)))")
        model.newTabOwedFrame.takePaid()?()
        owedFrameDrew()
    }

    /// Runs `body` once the page says its folder's trust question is drawn from the folder's answer: at once for a
    /// page that reads none, and for one that does not know the call or is gone. The page bounds its own read.
    fileprivate func afterTrustRead(_ body: @escaping () -> Void) {
        if let trustRead = model.newTabOwedFrame.trustRead { return trustRead(body) }
        // task-owner: one question to the page per owed frame; ends with the page's answer, or at once without a page
        Task { [weak self] in
            _ = try? await self?.callPageScript("await window.cmuxAcpmuxTrustRead?.();", timeout: .seconds(2)) // timeout: best-effort trust read before drawing the owed frame
            body()
        }
    }
}
