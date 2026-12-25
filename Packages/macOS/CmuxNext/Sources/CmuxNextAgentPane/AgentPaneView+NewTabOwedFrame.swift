public import AppKit
import CmuxNextPages
import CmuxNextWakeups
import Foundation

/// The frame a painted New Tab page owes its pane (``AgentPaneView/oweNewTabFrame()``).
struct AgentPaneNewTabOwedFrame {
    /// Counts the contexts owed for, so the frame of an earlier one does not pay for a later one.
    var serial: UInt64 = 0
    var owed = false
    /// How long a page that never answers keeps its debt. Shorter than the bound of the move that waits for it
    /// (``AgentPaneView/placeMovedChromiumPage(requiringFrame:moved:)``), so the debt ends first and the move
    /// shows the page.
    var limit: Duration = .seconds(2)
    /// The page's word that its folder's trust question is in place; a test's own instead of the page's.
    var trustRead: ((@escaping () -> Void) -> Void)?
    /// Runs once the owed frame is paid so a WebKit move cover waits for the new screen before revealing.
    var onPaid: (@MainActor () -> Void)?

    mutating func takePaid() -> (@MainActor () -> Void)? {
        let paid = onPaid
        onPaid = nil
        return paid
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

    /// Whether this page stands as `page`'s screen now: it painted, it draws that screen (the same folder and
    /// choices), and it owes no frame of it. Such a page shows in the frame its pane takes it; any other one that
    /// takes `page` draws first, and its pane waits for that frame. So a New Tab key takes a page that stands
    /// before one that does not (CmuxNextApp's `NewTabPage.open`; the spare pool's queue).
    public func standsAs(_ page: AgentPaneNewTab) -> Bool {
        model.hasPainted && !owesNewTabFrame && model.newTab?.drawsSameScreen(as: page) == true
    }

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
    func oweNewTabFrame() {
        let serial = model.newTabOwedFrame.serial &+ 1
        (model.newTabOwedFrame.serial, model.newTabOwedFrame.owed) = (serial, true)
        redraw.forgetRememberedFrame()
        let began = ContinuousClock.now
        let limit = DemandTimer(owner: "newTab.owedFrame.limit")
        limit.schedule(after: model.newTabOwedFrame.limit) { @MainActor [weak self] in
            withExtendedLifetime(limit) {}
            self?.payNewTabFrame(serial, by: "limit", since: began)
        }
        var waits = 2
        let next = { [weak self] in
            waits -= 1
            guard waits == 0, let self else { return }
            redraw.afterNextFrame { [weak self] in
                limit.cancel()
                self?.payNewTabFrame(serial, by: "frame", since: began)
            }
        }
        redraw.afterNextFrame(next)
        afterTrustRead(next)
    }

    /// The debt of context `serial` is paid: a move that kept the page out of its pane for it goes on
    /// (``owedFrameDrew()``). Nothing for a context another one followed, or one paid already.
    private func payNewTabFrame(_ serial: UInt64, by how: String, since began: ContinuousClock.Instant) {
        guard model.newTabOwedFrame.serial == serial, model.newTabOwedFrame.owed else { return }
        model.newTabOwedFrame.owed = false
        PagePictureJournal.note("new-tab owed-frame end by=\(how) ms=\(Int(AgentPaneSpareOpening.milliseconds(since: began)))")
        model.newTabOwedFrame.takePaid()?()
        owedFrameDrew()
    }

    /// Runs `body` once the page says its folder's trust question is drawn from the folder's answer: at once for a
    /// page that reads none, and for one that does not know the call or is gone. The page bounds its own read.
    private func afterTrustRead(_ body: @escaping () -> Void) {
        if let trustRead = model.newTabOwedFrame.trustRead { return trustRead(body) }
        // task-owner: one question to the page per owed frame; ends with the page's answer, or at once without a page
        Task { [weak self] in
            _ = try? await self?.callPageScript("await window.cmuxAcpmuxTrustRead?.();", timeout: .seconds(2)) // timeout: best-effort trust read before drawing the owed frame
            body()
        }
    }
}
