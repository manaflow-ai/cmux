import Foundation
import os

/// Sizes the pages of a `list-workspaces` read after its first to the link they come over
/// (`list-workspaces-page-bytes-v1`: the daemon takes `page_bytes`, a page's budget of row bytes,
/// within 64 KiB and 1 MiB).
///
/// The first page stays the daemon's 64 KiB: the first rows come as soon as they did. A page after
/// it asks for the row bytes the link carries in ``target``, shared among the pages on their way at
/// once (`WorkspaceSync.listWindow`). On a link that carries much more than six 64 KiB pages in a
/// round trip, those six left it idle until the next were asked for, a round trip later: a
/// 3,500-workspace list is 37 such requests, six round trips of waiting. Larger pages are fewer
/// requests, and the bytes on their way cover the round trip. On a slow link the pages stay as they
/// were: a long reply there is seconds a read that is cut loses.
///
/// The rate is read from the replies of this read: a reply's bytes over the time it took, from when
/// it was asked or from when the reply before it ended (pages asked together come one after
/// another), whichever is later. A first page's time is mostly its round trip, so the rate reads
/// low at first and the pages grow over the read; a page is at most ``growth`` times the largest
/// reply that has come, so one fast reading does not ask a megabyte of a link that carried 64 KiB
/// once. A slow reply lowers the next pages at once.
///
/// A Mac whose daemon does not list the capability has no sizer: its pages are asked as before.
final class ListPageSizer: Sendable {
    /// The daemon's page without `page_bytes`, and the least it gives with it.
    static let floor = 64 * 1024
    /// The most the daemon gives (cmux-tui `LIST_WORKSPACES_MAX_PAGE_BYTES`).
    static let cap = 1024 * 1024
    /// How long the pages on their way at once should take to come, in seconds.
    static let target: Double = 2
    /// A page is at most this many times the largest reply that has come.
    static let growth = 4

    private struct State: Sendable {
        /// Text bytes a second, over the last two replies.
        var rate: Double?
        var lastArrival: ContinuousClock.Instant?
        var previous: (bytes: Int, seconds: Double)?
        var largest: Int = ListPageSizer.floor
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// A reply of this read came: `textBytes` of it (after inflate), asked for at `asked`, whole at `arrived`.
    func note(textBytes: Int, asked: ContinuousClock.Instant, arrived: ContinuousClock.Instant) {
        state.withLock { state in
            let from: ContinuousClock.Instant = max(asked, state.lastArrival ?? asked)
            state.lastArrival = max(arrived, state.lastArrival ?? arrived)
            let took: Duration = arrived - from
            let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            guard textBytes > 0, seconds > 0 else { return }
            let before = state.previous ?? (bytes: 0, seconds: 0)
            state.rate = Double(textBytes + before.bytes) / (seconds + before.seconds)
            state.previous = (bytes: textBytes, seconds: seconds)
            state.largest = max(state.largest, textBytes)
        }
    }

    /// The `page_bytes` the next page asks for when `window` pages are on their way at once, or nil
    /// for the page as it was (no reply timed yet, or a link that carries no more than that).
    func pageBytes(window: Int) -> Int? {
        let (rate, largest): (Double?, Int) = state.withLock { ($0.rate, $0.largest) }
        guard let rate else { return nil }
        return Self.pageBytes(textBytesPerSecond: rate, window: window, largestReply: largest)
    }

    /// ``pageBytes(window:)``'s arithmetic.
    static func pageBytes(textBytesPerSecond: Double, window: Int, largestReply: Int) -> Int? {
        let share: Double = textBytesPerSecond * target / Double(max(1, window))
        let most = min(Double(cap), Double(max(floor, largestReply)) * Double(growth))
        let bytes = Int(min(share, most))
        return bytes > floor ? bytes : nil
    }

    /// How many rows a request for a page of `pageBytes` asks for, when a request for the page as it
    /// was asks for `rows` (three quarters of what a 64 KiB page held, `WorkspaceSync.snapshotList`):
    /// as many more as the page is larger.
    static func rows(_ rows: Int, pageBytes: Int?) -> Int {
        guard let pageBytes, pageBytes > floor else { return rows }
        let scaled: Double = Double(rows) * Double(pageBytes) / Double(floor)
        return max(rows, Int(min(scaled, Double(Int32.max))))
    }
}
