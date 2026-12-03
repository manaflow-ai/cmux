// DEBUG only: the Feed's return-to-top probe (MEM-CAP evidence, PR #73376).
#if DEBUG && os(iOS)
import os
import UIKit

/// `CMUX_MOBILE_FEED_RETURN_PROBE=NONCE` (with `CMUX_MOBILE_FEED_STRESS`): reads the Feed deep, returns
/// to the top the two ways a person does, and measures how far the top moves once it has landed.
/// In the app, not through XCUITest: an accessibility query walks every row of the list, and at a
/// thousand rows and more it did not finish (fleet, 2026-12-03). A UI test launches the app, records
/// the screen and attaches what this writes.
///
/// Each round: scroll down in bursts (resting between them, as a reader does, so pages load) until a
/// row #1,100 or older shows; the status bar's return; deep again; the "N new" pill's action once it
/// shows. The status bar's return is UIKit's path without the touch: `scrollViewShouldScrollToTop`,
/// then, when it says yes (base), an animated scroll to the top (UIKit's own also ends in
/// `scrollViewDidScrollToTop`, which the base list does not implement). After each return: the
/// landing (the offset at the top, no jump under way), then the offset and the first event row (id,
/// top) about every 16 ms (`n=`) until 3 s after the Feed's newest event is the first row (see
/// `measure`). Lines go to `Documents/memcap-return.txt` and the log (`dev.cmux.mobile`, `memcap`),
/// the last `MEMCAP-DONE`.
@MainActor
final class FeedReturnProbe {
    static let nonce = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_RETURN_PROBE"]
    static var shared: FeedReturnProbe?

    private weak var list: FeedListController?
    private let rounds = 2
    private var lines: [String] = []
    private let logger = Logger(subsystem: "dev.cmux.mobile", category: "memcap")
    private let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("memcap-return.txt")

    static func attach(_ list: FeedListController) {
        guard let nonce, shared == nil else { return }
        let probe = FeedReturnProbe(list: list)
        shared = probe
        probe.note("MEMCAP-START nonce=\(nonce)")
        Task { @MainActor in await probe.run() }
    }

    private init(list: FeedListController) {
        self.list = list
    }

    private func note(_ line: String) {
        lines.append(line)
        logger.notice("\(line, privacy: .public)")
        try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private var table: UITableView? { list?.collectionView }

    private func run() async {
        // The seed in, the first layout done.
        var rows = 0
        for _ in 0..<120 {
            await pause(0.5)
            rows = table.map { $0.numberOfSections > 1 ? $0.numberOfRows(inSection: 1) : 0 } ?? 0
            if rows > 0 { break }
        }
        await pause(4)
        note("MEMCAP-TOP rows=\(rows) first=\(first()?.id ?? "none")")
        for round in 0..<rounds {
            await deep(round: round)
            await statusBar(round: round)
            await deep(round: round)
            await pill(round: round)
        }
        note("MEMCAP-DONE")
    }

    /// The id of the event row on screen (`feed.row.<id>`), or nil.
    private func id(at path: IndexPath) -> String? {
        guard let id = table?.cellForRow(at: path)?.accessibilityIdentifier, id.hasPrefix("feed.row.") else { return nil }
        return String(id.dropFirst("feed.row.".count))
    }

    /// The first event row (section 1, row 0) when it is on screen: its id and its top on screen. A
    /// fold line (`feed.fold.*`) is no event row: none then (the stress seed rotates tabs, so row 0 is
    /// an event).
    private func first() -> (id: String, y: CGFloat)? {
        guard let table, table.numberOfSections > 1, table.numberOfRows(inSection: 1) > 0 else { return nil }
        let path = IndexPath(row: 0, section: 1)
        guard let id = id(at: path) else { return nil }
        return (id, table.rectForRow(at: path).minY - table.contentOffset.y)
    }

    private var topOffset: CGFloat { -(table?.adjustedContentInset.top ?? 0) }

    /// The oldest seeded event on screen (`stress-N`, the largest N).
    private func deepest() -> Int {
        guard let table else { return 0 }
        return (table.indexPathsForVisibleRows ?? []).compactMap { id(at: $0) }
            .compactMap { $0.hasPrefix("stress-") ? Int($0.dropFirst("stress-".count)) : nil }.max() ?? 0
    }

    private func deep(round: Int) async {
        guard let table else { return }
        let t0 = Date()
        var steps = 0
        while steps < 600, deepest() < 1100 {
            for _ in 0..<4 {
                let bottom = max(topOffset, table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom)
                table.setContentOffset(CGPoint(x: 0, y: min(bottom, table.contentOffset.y + table.bounds.height * 1.5)), animated: false)
                steps += 1
                await pause(0.05)
            }
            // A reader's pause: the list rests and the pages near the edges come in.
            await pause(0.4)
        }
        note("MEMCAP-DEEP round=\(round) steps=\(steps) deepest=#\(deepest())\(deepest() < 1100 ? " shallow" : "") seconds=\(Int(Date().timeIntervalSince(t0)))")
        await pause(1)
    }

    private func statusBar(round: Int) async {
        guard let table else { return }
        // As UIKit does for a status-bar tap: the delegate first, then its own scroll to the top.
        let known = newestKnown()
        let uikit = table.delegate?.scrollViewShouldScrollToTop?(table) ?? true
        if uikit { table.setContentOffset(CGPoint(x: table.contentOffset.x, y: topOffset), animated: true) }
        await measure("round=\(round) via=statusbar-\(uikit ? "uikit" : "list")", newest: known)
    }

    private func pill(round: Int) async {
        guard let list else { return }
        // The pill's own condition (`FeedScreen.newPill`): rows new above the reader plus live
        // events not yet in the list (deep on the head, they wait in the store), the list off its top.
        func count() -> Int { list.control.newAbove + list.context.store.unseenNewIDs.count }
        let t0 = Date()
        while count() == 0 || list.control.atTop, Date().timeIntervalSince(t0) < 30 { await pause(0.2) }
        let shown = count()
        guard shown > 0, !list.control.atTop else {
            note("MEMCAP-SLIDE round=\(round) via=pill landed=no-pill")
            return
        }
        // The pill's action (`FeedScreen`: `list.scrollToTop()`).
        let known = newestKnown()
        list.control.scrollToTop()
        await measure("round=\(round) via=pill count=\(shown)", newest: known)
    }

    private static func live(_ id: String) -> Int? {
        id.hasPrefix("stress-live-") ? Int(id.dropFirst("stress-live-".count)) : nil
    }

    /// The newest live event the Feed has (in the list's window or waiting as unseen), before a return:
    /// the return has come back to the Feed's newest once a row this new or newer is first.
    private func newestKnown() -> Int {
        guard let store = list?.context.store else { return -1 }
        return (store.visibleItems.map(\.id) + store.unseenNewIDs).compactMap(Self.live).max() ?? -1
    }

    /// From the moment the offset is at the top with no jump under way (what the reader sees as landed),
    /// samples the offset and the first row until 3 s after the first row is the Feed's newest (at most
    /// 20 s). Every first-row change before the newest shows is a displacement the reader sees (the
    /// head's window swapping in its newest from disk); after it, a newer live event taking the first
    /// place is an arrival.
    private func measure(_ label: String, newest known: Int) async {
        guard let table, let list else { return }
        let t0 = Date()
        var landed: TimeInterval?
        while Date().timeIntervalSince(t0) < 60 {
            if !list.control.jumpingToTop, abs(table.contentOffset.y - topOffset) < 1, first() != nil {
                landed = Date().timeIntervalSince(t0)
                break
            }
            await pause(1.0 / 60)
        }
        guard let landed, let start = first() else {
            note("MEMCAP-SLIDE \(label) landed=no atTop=\(list.control.atTop) offTop=\(Int(table.contentOffset.y - topOffset)) first=\(first()?.id ?? "none")")
            return
        }
        func isNewest(_ id: String) -> Bool { (Self.live(id) ?? -1) >= known }
        var newestAt: TimeInterval? = isNewest(start.id) ? 0 : nil
        var newest = Self.live(start.id) ?? -1
        var last = start
        var offsetSlide: CGFloat = 0, rowSlide: CGFloat = 0
        var displaced = 0, arrivals = 0, samples = 0
        var atTopAt: TimeInterval? = list.control.atTop ? 0 : nil
        var trail: [String] = []
        let s0 = Date()
        while true {
            let t = Date().timeIntervalSince(s0)
            if t >= 20 || (newestAt.map { t - $0 >= 3 } ?? false) { break }
            await pause(1.0 / 60)
            samples += 1
            let at = Date().timeIntervalSince(s0)
            if atTopAt == nil, list.control.atTop { atTopAt = at }
            offsetSlide = max(offsetSlide, abs(table.contentOffset.y - topOffset))
            guard let now = first() else {
                trail.append("\(String(format: "%.2f", at)):gone")
                continue
            }
            // The list's first row stays where it landed (a live arrival takes its place there).
            rowSlide = max(rowSlide, abs(now.y - start.y))
            if now.id != last.id {
                if newestAt != nil, let k = Self.live(now.id), k > newest { newest = k; arrivals += 1 } else { displaced += 1 }
                trail.append("\(String(format: "%.2f", at)):\(now.id)@\(Int(now.y))")
            }
            if newestAt == nil, isNewest(now.id) {
                newestAt = at
                newest = max(newest, Self.live(now.id) ?? -1)
            }
            last = now
        }
        func f(_ v: TimeInterval?) -> String { v.map { String(format: "%.2f", $0) } ?? "no" }
        let firstLabel = "\(start.id)@\(String(format: "%.1f", start.y))"
        note("MEMCAP-SLIDE \(label) landed=\(String(format: "%.2f", landed))s newestShownAfter=\(f(newestAt))s atTopAfter=\(f(atTopAt))s knownNewest=stress-live-\(known) maxSlide=\(String(format: "%.1f", max(offsetSlide, rowSlide)))pt offsetSlide=\(String(format: "%.1f", offsetSlide)) rowSlide=\(String(format: "%.1f", rowSlide)) firstRow=\(firstLabel) firstRowDisplaced=\(displaced) liveArrivals=\(arrivals) n=\(samples) changes=[\(trail.joined(separator: " "))]")
        await pause(1)
    }
}
#endif
