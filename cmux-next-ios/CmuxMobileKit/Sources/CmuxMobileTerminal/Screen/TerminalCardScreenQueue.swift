import CoreGraphics
import Foundation

/// The order the app reads terminal screens as text for grid cards (`read-screen`).
///
/// Every card that was built sent its own read at once, each on a channel of its own: a
/// workspace of twenty terminals opened twenty channels when its list arrived and twenty more
/// when its grid opened. A card needs the text only while it has no frame of its page (a frame
/// is the terminal as the phone draws it; the text is the Mac's rows in one colour at the Mac's
/// width), so reads are few, and they go out one at a time for the whole app:
/// - never for a tab the Mac parked (no shell yet: a read of its screen would start it);
/// - never for a tab that has a frame;
/// - a card the grid built first, then the grid's own asks, then cards prepared ahead of any
///   grid, each in the order asked.
public struct TerminalCardScreenQueue<ID: Hashable & Sendable>: Sendable {
    public enum Rank: Int, Comparable, Sendable {
        /// The grid built the card: it shows, or is about to.
        case card
        /// The grid opened, or the Mac drew output while it shows.
        case grid
        /// The card was prepared when its workspace's list arrived, before any grid.
        case prepared

        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// What decides whether a tab's screen is read at all.
    public struct Facts: Equatable, Sendable {
        /// The Mac parked the tab (`WorkspaceTab.isParked`).
        public var parked: Bool
        /// The tab has a frame of its page (this launch's, or one kept from an earlier launch).
        public var hasFrame: Bool

        public init(parked: Bool, hasFrame: Bool) {
            self.parked = parked
            self.hasFrame = hasFrame
        }

        public var wantsText: Bool { !parked && !hasFrame }
    }

    private var waiting: [(id: ID, rank: Rank, order: Int)] = []
    private var asked = 0
    /// The one read that is out.
    public private(set) var inFlight: ID?

    public init() {}

    public var waitingCount: Int { waiting.count }

    /// Asks for `id`'s screen; false when it is not read at all (`Facts.wantsText`). An ask for
    /// a tab already waiting keeps its place, unless its rank is better: then it joins that
    /// rank's end (the grid builds its cards nearest the screen first, and that is their order).
    @discardableResult
    public mutating func ask(_ id: ID, rank: Rank, facts: Facts) -> Bool {
        guard facts.wantsText else { return false }
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            guard rank < waiting[index].rank else { return true }
            asked += 1
            waiting[index] = (id, rank, asked)
            return true
        }
        asked += 1
        waiting.append((id, rank, asked))
        return true
    }

    /// The read to send now, and the waiting asks dropped because their tab got a frame or was
    /// parked meanwhile (`facts`, read now). No read while one is out.
    public mutating func next(_ facts: (ID) -> Facts) -> (send: ID?, dropped: [ID]) {
        guard inFlight == nil else { return (nil, []) }
        var dropped: [ID] = []
        while let index = waiting.indices.min(by: { (waiting[$0].rank, waiting[$0].order) < (waiting[$1].rank, waiting[$1].order) }) {
            let id = waiting.remove(at: index).id
            guard facts(id).wantsText else { dropped.append(id); continue }
            inFlight = id
            return (id, dropped)
        }
        return (nil, dropped)
    }

    /// The read that was out answered or failed: the next may go.
    public mutating func finished(_ id: ID) {
        if inFlight == id { inFlight = nil }
    }

    /// The tab went away: its waiting ask goes (a read already out is let finish).
    public mutating func remove(_ id: ID) {
        waiting.removeAll { $0.id == id }
    }

    /// Every waiting ask goes (another account, live data stopped).
    public mutating func reset() {
        waiting = []
    }
}

/// Whether a frame of a tab's page stands for it on a card `pageWidth` points wide. A frame is
/// the page as it was drawn: one kept from an earlier launch at another width (the phone
/// turned, another window size) would be scaled to the card's, its rows at another font size
/// than the page's, so the Mac's screen as text is read for that card and shown instead when it
/// arrives. Until then (and when no text comes) the frame still shows: never a placeholder
/// over a frame. A page opened in this launch draws its own frame.
public enum TerminalCardFrameFit {
    /// The frame was drawn at this page width (or by this launch's page).
    public static func fits(frameWidth: CGFloat?, started: Bool, pageWidth: CGFloat) -> Bool {
        guard let frameWidth else { return false }
        return started || abs(frameWidth - pageWidth) <= 1
    }

    /// What the card's choice takes as "has a frame" (`TerminalCardContent.choose`).
    public static func shows(frameWidth: CGFloat?, started: Bool, pageWidth: CGFloat, screenText: String?) -> Bool {
        guard frameWidth != nil else { return false }
        if fits(frameWidth: frameWidth, started: started, pageWidth: pageWidth) { return true }
        return !(screenText?.contains(where: { !$0.isWhitespace }) ?? false)
    }
}

#if os(iOS)
import UIKit

extension TerminalModel {
    /// The page width (points) the card's frame was drawn at; nil without a frame. A still is
    /// rendered at `TerminalViewController.snapshotScale` pixels a point, and one read back from
    /// its file has no scale of its own, so the width is counted in pixels.
    public var cardFramePageWidth: CGFloat? {
        guard let snapshot else { return nil }
        return snapshot.size.width * snapshot.scale / TerminalViewController.snapshotScale
    }
}
#endif
