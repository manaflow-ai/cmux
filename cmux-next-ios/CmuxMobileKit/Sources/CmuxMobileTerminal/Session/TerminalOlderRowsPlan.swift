import CoreGraphics
import Foundation

/// When older rows are asked for, and how many, from where a gesture is taking the page.
///
/// The phone holds a window of the Mac's history, and the rows above it take a fetch to arrive:
/// a round trip, the Mac's replay and its parse. The reader must not get to the oldest row held
/// before they do, or the page stops and springs back at a row that is not the start of the
/// history. A fixed distance from that row cannot say when to ask: a hard flick, or flick after
/// flick, crosses any distance in less than a fetch takes (a recording of a phone, 2026-12-15:
/// 37,000 pt/s over half a second and up to 95,000 pt/s, against a fetch of about 300 ms asked
/// 7,000 pt from the top; the reader was at the oldest row 50 to 100 ms after each ask).
/// So the ask is made by time: where the page will be when rows asked for now can be there.
struct TerminalOlderRowsPlan {
    /// A fling keeps 0.998 of its speed each millisecond (UIScrollView's normal rate): from
    /// `speed` pt/s it travels `speed / flingDecay` points more.
    static let flingDecay: CGFloat = 2.002
    /// The fetch time assumed before one was measured, seconds.
    static let firstFetchSeconds: CFTimeInterval = 0.5
    /// A fetch asked now is counted as landing after this many of the last one: the next replay
    /// holds more rows than the last, and a link's round trips vary.
    static let fetchMargin: CGFloat = 2

    /// The last fetch, from the ask to its rows on the page, seconds.
    private(set) var fetchSeconds: CFTimeInterval = TerminalOlderRowsPlan.firstFetchSeconds

    mutating func fetched(in seconds: CFTimeInterval) {
        guard seconds > 0 else { return }
        fetchSeconds = min(4, max(0.05, seconds))
    }

    /// The highest point (the lowest offset) the gesture takes the page to by the time a fetch
    /// asked now is in: where its fling comes to rest, and where the reader's pace of the last
    /// half second has them by then (a reader flicking again and again keeps that pace).
    func reach(offsetY: CGFloat, speed: CGFloat, pace: CGFloat) -> CGFloat {
        var reach = offsetY
        if speed < 0 { reach = min(reach, offsetY + speed / Self.flingDecay) }
        if pace < 0 { reach = min(reach, offsetY + pace * CGFloat(fetchSeconds) * Self.fetchMargin) }
        return reach
    }

    /// Rows to fetch above the oldest row held (at `topY`), so that `lead` points of rows are
    /// still above the page at `reach`; 0 while the page stays further than `lead` below it.
    func rowsWanted(reach: CGFloat, topY: CGFloat, lead: CGFloat, rowHeight: CGFloat) -> Int {
        guard rowHeight > 0, reach < topY + lead else { return 0 }
        return max(1, Int(((topY + lead - reach) / rowHeight).rounded(.up)))
    }
}

/// The page's speed under a gesture, from the offsets its scroll view reported.
struct TerminalScrollSpeed {
    private var samples: [(at: CFTimeInterval, y: CGFloat)] = []
    /// How far back the pace looks, seconds.
    static let paceWindow: CFTimeInterval = 0.5

    /// The page is at `y` now.
    mutating func moved(to y: CGFloat, at time: CFTimeInterval) {
        if let last = samples.last, time - last.at < 0.001 {
            samples[samples.count - 1].y = y
            return
        }
        samples.append((time, y))
        let cut = samples.firstIndex { time - $0.at <= Self.paceWindow } ?? samples.count - 1
        if cut > 0 { samples.removeFirst(cut) }
    }

    /// The content moved under the page by `distance` (rows added above, a prune): no speed of the reader's.
    mutating func contentMoved(by distance: CGFloat) {
        for index in samples.indices { samples[index].y += distance }
    }

    /// The page came to rest: the next gesture starts its own pace.
    mutating func rested() { samples.removeAll(keepingCapacity: true) }

    /// Points a second over the last few frames (negative: toward older rows).
    var speed: CGFloat { rate(over: 0.04) }

    /// Points a second over the last half second: what flick after flick adds up to.
    var pace: CGFloat { rate(over: Self.paceWindow) }

    private func rate(over window: CFTimeInterval) -> CGFloat {
        guard let last = samples.last, samples.count > 1 else { return 0 }
        let first = samples.first { last.at - $0.at <= window } ?? last
        let span = last.at - first.at
        guard span >= 0.004 else { return 0 }
        return (last.y - first.y) / CGFloat(span)
    }
}
