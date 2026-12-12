public import AppKit
import CmuxNextWakeups

/// The last frame of each file page tab that closed (a Markdown file, a file in the editor), kept for Reopen Closed
/// Tab.
///
/// A file tab that closes lets its page go, and Reopen Closed Tab makes the page anew: until that page had read its
/// file and drawn it, the pane showed the tab before it, then an empty page. So the page is pictured as its tab
/// closes, while its view still draws (in its pane, or waiting drawn out of sight, ``DrawnParkable``), and the tab
/// that comes back stands over that picture until its own first frame
/// (``PageUnseenPlacement/standIn(over:top:clock:)``).
///
/// Bounded: the newest ``limit`` pictures, each given once. A picture that is not in within ``deadline`` is given
/// up, so a closing tab's view never waits on a renderer that does not answer. None is taken of a tab whose page
/// does not draw as it closes (behind another tab for longer than it waits drawn, Low Power Mode, a page that never
/// painted): the tab that comes back stands over its pane's ground.
@MainActor
public final class ClosedPagePictures {
    /// A kept picture.
    public struct Picture {
        /// The page's last frame, at its size in points.
        public let image: NSImage
        /// How far under its page view's top the picture's pixels start (a Chromium page's frame band).
        public let top: CGFloat
    }

    /// Pictures kept, a constant cost whatever was closed: Reopen Closed Tab takes the newest closed tab first.
    public static let limit = 2
    /// How long a closing tab's picture may take.
    public static let deadline: Duration = .seconds(2)

    private struct Wait {
        let top: CGFloat
        let timer: DemandTimer
        let done: @MainActor () -> Void
    }

    /// Oldest first, each tab once.
    private var kept: [(tab: String, picture: Picture)] = []
    /// The closing tabs whose picture is being taken.
    private var waits: [String: Wait] = [:]
    private let clock: any Clock<Duration>
    /// Tests give the picture without a page engine.
    var snapshotOverride: (@MainActor (any DrawnWebParkable) async -> NSImage?)?

    /// - Parameter clock: times ``deadline``; a test gives its own.
    public init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    /// The tabs a picture is kept of, oldest first (tests, debug).
    public var tabs: [String] { kept.map(\.tab) }

    /// Tab `tab` closed. Its page is pictured when `view` draws now, then `done` runs: the view may go. `done` runs
    /// at once when there is nothing to picture. A picture kept of the tab before is void either way.
    public func keep(_ view: (any DrawnWebParkable)?, of tab: String, then done: @escaping @MainActor () -> Void) {
        kept.removeAll { $0.tab == tab }
        guard waits[tab] == nil, let view, view.window?.contentView != nil, !view.isHiddenOrHasHiddenAncestor, view.keepsDrawnNow else { return done() }
        let timer = DemandTimer(owner: "ClosedPagePictures.deadline", clock: clock)
        waits[tab] = Wait(top: view.drawnWebPage?.showsChromium == true ? PageWebView.chromiumFrameBand : 0, timer: timer, done: done)
        timer.schedule(after: Self.deadline) { @MainActor [weak self] in self?.finish(tab, nil) }
        let snapshot = snapshotOverride
        // task-owner: one picture of a closing tab's page; it ends with the picture, and the deadline lets the view go without it
        Task { [weak self] in
            let image: NSImage? = if let snapshot { await snapshot(view) } else { await view.drawnPicture() }
            self?.finish(tab, image)
        }
    }

    /// The picture of `tab` is in, or its deadline passed (`image` nil): the first of the two counts.
    private func finish(_ tab: String, _ image: NSImage?) {
        guard let wait = waits.removeValue(forKey: tab) else { return }
        wait.timer.cancel()
        if let image {
            kept.append((tab, Picture(image: image, top: wait.top)))
            if kept.count > Self.limit { kept.removeFirst(kept.count - Self.limit) }
        }
        wait.done()
    }

    /// The picture kept of closed tab `tab`, given once.
    public func take(_ tab: String) -> Picture? {
        kept.firstIndex { $0.tab == tab }.map { kept.remove(at: $0).picture }
    }
}
