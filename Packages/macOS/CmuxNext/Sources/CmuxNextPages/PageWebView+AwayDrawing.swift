public import AppKit
public import CmuxNextDesign
import CmuxNextWakeups

/// A Chromium page that lies out of sight in its window: a New Tab spare in its off-screen parking, a kept
/// closed chat, the reserved Cmd-N workspace's page, a moved page held outside the window. Its child window
/// ignores the alpha that keeps it out of sight, so such a page used to stay visible to Chromium for as long
/// as it waited there: never frozen or released, its renderer and the GPU process kept working for a page
/// nobody sees (CMUX-571, cmux#43767: 150 s after the last chat opened, 3 of 4 live pages reported visible,
/// with the Chromium GPU process at 93 wakeups/s and 210 MB against 1.0/s and 49 MB empty).
///
/// Such a page draws only while something waits for it to, as a background tab in Chrome renders only for
/// a capture: until its document painted, until it drew a frame at the size it waits at (a spare paints
/// before it is adopted, so a Cmd-T shows a page already drawn), while a frame wait or a picture of it runs,
/// and while its owner holds it away until it shows (``PageWebView/drawsWhileAway``). Then it reports
/// hidden, like a chat behind another tab, and keeps the frame it drew.
///
/// A page that has not painted draws out of sight for ``unpaintedBound`` at most: a New Tab spare whose renderer
/// hung or whose document never paints otherwise reported visible for as long as it stayed parked, keeping the GPU
/// process drawing a page nobody sees, and out of reach of the hidden hung page bound (`BrowserHiddenHangBound`,
/// which acts only on a hidden page). Past the bound it reports hidden; shown on screen, held, or a new document, it
/// draws again.
@MainActor
final class PageAwayDrawing {
    /// Frame waits and pictures in flight (``PageWebView/afterNextFrame(_:)``, ``PageWebView/afterFrame(at:_:)``,
    /// ``PageWebView/snapshot()``): the page draws for them wherever it is.
    var holds = 0
    /// The size the page drew a frame at while out of sight; nil when it has not since its document painted.
    var drawnSize: CGSize?
    /// The page showed and was then told hidden in place (its pane hid it, or it left its window), and has drawn no
    /// frame since (``PageWebView/hiddenSinceDrawn``).
    var hiddenSinceDrawn = false
    /// The size a frame wait of its own runs for now (``PageWebView/drawAwayIfNeeded()``).
    var drawing: CGSize?
    /// How long a page that has not painted draws out of sight (a first paint takes well under 1 s; a cold page
    /// under load, a few).
    static let unpaintedBound: Duration = .seconds(10)
    /// The clock ``unpaintedBound`` runs on (tests end it at once).
    var clock: any Clock<Duration> = ContinuousClock()
    /// The page out of sight drew ``unpaintedBound`` without painting: it reports hidden until it shows, a hold
    /// takes it, or a new document starts.
    var unpaintedExpired = false
    private(set) lazy var unpaintedTimer = DemandTimer(owner: "page.away-unpainted", clock: clock)

    /// Starts the bound once per stay out of sight.
    func armUnpaintedBound(_ expire: @escaping @MainActor @Sendable () -> Void) {
        guard !unpaintedExpired, !unpaintedTimer.isScheduled else { return }
        unpaintedTimer.schedule(after: Self.unpaintedBound) { @MainActor in expire() }
    }

    /// The page shows, painted, or a new document starts: the next stay out of sight gets the whole bound.
    func resetUnpaintedBound() {
        unpaintedTimer.cancel()
        unpaintedExpired = false
    }
}

/// The reserved Cmd-N workspace shows (`WorkspaceContentView.setParked(false)`): it moves into the window
/// and its alpha comes back, which no layout of the page follows, so the page shows to Chromium again here.
extension PageWebView: ParkingObserver {
    public func parkingDidChange() { setChromiumVisibility(true) }
}

extension PageWebView {
    /// Whether the page lies out of sight in its window: wholly outside the window's content, or in an
    /// off-screen parking (``PageOffscreenParking``).
    var inOffscreenParking: Bool { offscreenParking != nil }

    /// The off-screen parking the page waits in, if any.
    var offscreenParking: PageOffscreenParking? {
        sequence(first: self as NSView, next: \.superview).dropFirst().lazy.compactMap { $0 as? PageOffscreenParking }.first
    }

    /// Whether a page out of sight draws now: until it painted and drew at the size it waits at, while
    /// a frame wait or picture of it runs, and while its owner holds it away (``drawsWhileAway``).
    /// A page that has not painted draws for ``PageAwayDrawing/unpaintedBound`` at most.
    var drawsAway: Bool {
        if drawsWhileAway || awayDrawing.holds > 0 { return true }
        guard hasPainted else { return !awayDrawing.unpaintedExpired }
        return awayDrawing.drawnSize != bounds.size
    }

    /// The painted page was told hidden where it showed (its pane hid it: a closed tab, a tab behind another), and has
    /// drawn no frame since: Chromium need not keep the frame of a hidden page, so shown again it may have nothing to
    /// show until it draws (Undo of a Cmd-W showed the kept chat without its transcript for 3 to 4 refreshes). A move
    /// back into a pane waits for its frame (``AgentPaneView/placeMovedChromiumPage(requiringFrame:keepsDrawnFrame:moved:)``).
    public var hiddenSinceDrawn: Bool { awayDrawing.hiddenSinceDrawn }

    /// A frame wait ended while Chromium was told the page shows, in place: it drew where it shows since it was hidden.
    /// A frame out of sight (the kept page's parking, a move held outside the window) does not count: the page reports
    /// hidden again after it, and the pane that takes it back cannot show that frame.
    func frameWaitEnded() {
        if chromiumSession?.shows == true, !inOffscreenParking, !liesOutsideWindowContent { awayDrawing.hiddenSinceDrawn = false }
    }

    /// The page drew at its size and shows in its pane now (a move's frame wait outside the window ended, or its bound
    /// passed): it owes no frame since it was hidden.
    public func shownAfterItsFrame() { awayDrawing.hiddenSinceDrawn = false }

    /// A page out of sight that draws before it painted: past ``PageAwayDrawing/unpaintedBound`` it reports hidden.
    func boundUnpaintedAwayDrawing() {
        guard !hasPainted, !drawsWhileAway, awayDrawing.holds == 0 else { return }
        awayDrawing.armUnpaintedBound { [weak self] in
            guard let self, !hasPainted else { return }
            awayDrawing.unpaintedExpired = true
            setChromiumVisibility(true)
        }
    }

    /// A painted page out of sight that has not drawn at its size there: one frame wait at that size, after
    /// which it reports hidden (the wait's hold ends with it).
    func drawAwayIfNeeded() {
        let size = bounds.size
        guard hasPainted, !drawsWhileAway, awayDrawing.holds == 0, awayDrawing.drawnSize != size,
              awayDrawing.drawing != size, size.width >= 1, size.height >= 1 else { return }
        awayDrawing.drawing = size
        afterFrame(at: size) { [weak self] in
            guard let self, awayDrawing.drawing == size else { return }
            awayDrawing.drawing = nil
            awayDrawing.drawnSize = size
        }
    }

    /// Something waits for the page to draw (a frame wait, a picture): a Chromium page out of sight shows
    /// to Chromium until ``releaseAwayDrawing()``. True when it took a hold (a Chromium page), which the
    /// caller then releases once.
    func holdAwayDrawing() -> Bool {
        guard chromiumSession != nil else { return false }
        awayDrawing.holds += 1
        if awayDrawing.holds == 1 { setChromiumVisibility(true) }
        return true
    }

    /// The wait ``holdAwayDrawing()`` took ended. Callers release after their waiter ran, so a picture that
    /// waiter starts at once (a spare's cover after its frame) holds the page drawing first.
    func releaseAwayDrawing() {
        guard awayDrawing.holds > 0 else { return }
        awayDrawing.holds -= 1
        if awayDrawing.holds == 0 { setChromiumVisibility(true) }
    }
}
