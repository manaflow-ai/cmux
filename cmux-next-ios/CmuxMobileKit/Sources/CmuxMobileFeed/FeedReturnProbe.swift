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
/// Each round: scroll down in bursts (resting between them, as a reader does, so pages load) to
/// #1,500, and where the store has a newer spill (the head) on until its newest went to disk; the
/// status bar's return through UIKit's own path (`_scrollToTopIfPossible:`, which asks the list's
/// `scrollViewShouldScrollToTop`), without the touch; deep again; the "N new" pill's action once it
/// shows. After each return: the landing (the offset at the top, no jump under way), then the offset
/// and the first event row (id, top) about every 16 ms (`n=`) until 3 s after the Feed's newest event
/// is the first row (see `measure`). The DEEP lines and each landing carry the store's spill counts.
/// Lines go to `Documents/memcap-return.txt` and the log (`dev.cmux.mobile`, `memcap`), the last
/// `MEMCAP-DONE`. Run it with `CMUX_MOBILE_FEED_STRESS_PLAIN=1`: open asks and failures stay in
/// memory whatever the window, and the default seed's asks keep the head from ever spilling.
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
        note("MEMCAP-TOP rows=\(rows) first=\(first()?.id ?? "none") \(spillLabel())")
        // Parity stages, one per item, labeled on screen for the clips.
        stage("2 status bar")
        await deep(round: 0)
        await statusBar(round: 0)
        stage("1 pill")
        await deep(round: 1)
        await pill(round: 1)
        stage("3 window top")
        await deep(round: 2)
        await windowTop()
        stage("1 pill back")
        await pill(round: 2)
        stage("4 filter")
        await filters()
        stage("done")
        note("MEMCAP-DONE")
    }

    private var label: UILabel?

    /// Names the stage on screen (the clips are cut by it) and in the lines.
    private func stage(_ name: String) {
        note("MEMCAP-STAGE \(name) t=\(String(format: "%.2f", Date().timeIntervalSince(started)))")
        guard let window = table?.window else { return }
        let label = self.label ?? {
            let label = UILabel()
            label.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
            label.textColor = .white
            label.backgroundColor = UIColor.systemRed.withAlphaComponent(0.85)
            label.textAlignment = .center
            window.addSubview(label)
            self.label = label
            return label
        }()
        label.text = " \(name) "
        label.sizeToFit()
        label.frame.origin = CGPoint(x: 8, y: window.safeAreaInsets.top + 2)
        window.bringSubviewToFront(label)
    }

    private let started = Date()

    /// Rests at the window's top: the offset at the list's top while deep, then 3 s of the first row
    /// (its id and top) and the offset. A move is the reader's row moving; a return is the first row
    /// becoming another without a touch.
    private func windowTop() async {
        guard let table else { return }
        table.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        await pause(0.2)
        guard let start = first() else {
            note("MEMCAP-WINDOWTOP no-first-row \(spillLabel())")
            return
        }
        var rowSlide: CGFloat = 0, offsetSlide: CGFloat = 0, changes: [String] = []
        var last = start.id
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 3 {
            await pause(1.0 / 60)
            offsetSlide = max(offsetSlide, abs(table.contentOffset.y - topOffset))
            if let y = y(of: start.id) { rowSlide = max(rowSlide, abs(y - start.y)) }
            if let now = first()?.id, now != last {
                changes.append("\(String(format: "%.2f", Date().timeIntervalSince(t0))):\(now)")
                last = now
            }
        }
        note("MEMCAP-WINDOWTOP first=\(start.id)@\(String(format: "%.1f", start.y)) rowSlide=\(String(format: "%.1f", rowSlide))pt offsetSlide=\(String(format: "%.1f", offsetSlide))pt firstRowChanges=\(changes.count) [\(changes.joined(separator: " "))] \(spillLabel())")
    }

    /// The top on screen of the row `id` when it is on screen.
    private func y(of id: String) -> CGFloat? {
        guard let table else { return nil }
        for path in table.indexPathsForVisibleRows ?? [] where self.id(at: path) == id {
            return table.rectForRow(at: path).minY - table.contentOffset.y
        }
        return nil
    }

    /// At the top: a filter most events match (`.finished`: every plain event), read to its end; then
    /// one nothing matches (`.errors` on a plain seed: "No matching events"); then all again.
    private func filters() async {
        guard let table, let store = list?.context.store else { return }
        table.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        await pause(1)
        store.filter = .finished
        await pause(1.5)
        note("MEMCAP-FILTER finished at-top first=\(first()?.id ?? "none") visible=\(store.visibleItems.count) \(spillLabel())")
        var steps = 0, still = 0, deepestSeen = deepest()
        while steps < 600, still < 6 {
            for _ in 0..<4 {
                let bottom = max(topOffset, table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom)
                table.setContentOffset(CGPoint(x: 0, y: min(bottom, table.contentOffset.y + table.bounds.height * 1.5)), animated: false)
                steps += 1
                await pause(0.05)
            }
            await pause(0.4)
            let d = deepest()
            if d > deepestSeen { deepestSeen = d; still = 0 } else { still += 1 }
        }
        note("MEMCAP-FILTER finished end deepest=#\(deepestSeen) last=\(store.visibleItems.last?.id ?? "none") visible=\(store.visibleItems.count) steps=\(steps) \(spillLabel())")
        table.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
        await pause(1)
        store.filter = .errors
        await pause(3)
        note("MEMCAP-FILTER errors visible=\(store.visibleItems.count) rows=\(table.numberOfSections > 1 ? table.numberOfRows(inSection: 1) : -1) \(spillLabel())")
        store.filter = .all
        await pause(2)
        note("MEMCAP-FILTER all first=\(first()?.id ?? "none") \(spillLabel())")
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

    /// The depth both sides read to: past the head's cap (1,000 events) with a plain seed.
    private let depth = 1500

    /// The store's spill counts. `newerOnDisk` is read by reflection: the merge base has no newer
    /// spill (nil there), and the probe is the same file on both sides.
    private func spillCounts() -> (items: Int, older: Int, newer: Int?) {
        guard let store = list?.context.store else { return (0, 0, nil) }
        let newer = Mirror(reflecting: store).children
            .first { $0.label == "_newerOnDisk" || $0.label == "newerOnDisk" }?.value as? Int
        return (store.items.count, store.olderOnDisk, newer)
    }

    private func spillLabel() -> String {
        let c = spillCounts()
        return "items=\(c.items) olderOnDisk=\(c.older) newerOnDisk=\(c.newer.map(String.init) ?? "n/a")"
    }

    /// Reads down to `depth`; where the store has a newer spill (the head), on until its newest went to
    /// disk (`newerOnDisk > 0`), at most to #2,900, so the return reads them back.
    private var drift: CGFloat = 0
    private var lost = 0

    private func deep(round: Int) async {
        guard let table else { return }
        drift = 0
        lost = 0
        let t0 = Date()
        var steps = 0
        func done() -> Bool {
            let d = deepest()
            guard d >= depth else { return false }
            guard let newer = spillCounts().newer else { return true }
            return newer > 0 || d >= 2900
        }
        while steps < 1200, !done() {
            for _ in 0..<4 {
                let bottom = max(topOffset, table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom)
                table.setContentOffset(CGPoint(x: 0, y: min(bottom, table.contentOffset.y + table.bounds.height * 1.5)), animated: false)
                steps += 1
                await pause(0.05)
            }
            // A reader's pause: the list rests and the pages near the edges come in. The row in the
            // middle of the screen must not move meanwhile (pages land above and below the reader).
            let mid = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted().dropFirst(1).first.flatMap { path in
                id(at: path).map { ($0, table.rectForRow(at: path).minY - table.contentOffset.y) }
            }
            await pause(0.4)
            if let mid {
                if let y = y(of: mid.0) { drift = max(drift, abs(y - mid.1)) } else { lost += 1 }
            }
        }
        await pause(1)
        let d = deepest()
        let newer = spillCounts().newer
        // `extended`: read past `depth` because nothing had gone to disk above yet (compare only rounds
        // where neither side is extended); `n/a` on a store that spilled older rows may also mean the
        // reflection lost `newerOnDisk` (the head has it).
        let flag = d < depth ? " shallow" : (newer == 0 ? " no-newer-on-disk" : "") + (d > depth + 100 && newer != nil ? " extended" : "")
        note("MEMCAP-DEEP round=\(round) steps=\(steps) deepest=#\(d)\(flag) \(spillLabel()) seconds=\(Int(Date().timeIntervalSince(t0))) readerDrift=\(String(format: "%.1f", drift))pt readerLost=\(lost)")
    }

    /// A status-bar tap's own path in UIKit (`_scrollToTopIfPossible:`, which asks the delegate's
    /// `scrollViewShouldScrollToTop` and then scrolls as UIKit does), without the touch. Where the
    /// selector is missing: the delegate, then an animated scroll to the top (logged as such).
    private func statusBar(round: Int) async {
        guard let table else { return }
        let known = newestKnown()
        let before = spillLabel()
        let selector = NSSelectorFromString("_scrollToTopIfPossible:")
        let via: String
        if table.responds(to: selector), let imp = table.method(for: selector) {
            // A BOOL argument: called through its C signature (`perform(_:with:)` passes an object).
            typealias ScrollToTop = @convention(c) (AnyObject, Selector, Bool) -> Bool
            let scrolled = unsafeBitCast(imp, to: ScrollToTop.self)(table, selector, true)
            via = scrolled ? "uikit" : "uikit-declined"
        } else {
            let scrolls = table.delegate?.scrollViewShouldScrollToTop?(table) ?? true
            if scrolls { table.setContentOffset(CGPoint(x: table.contentOffset.x, y: topOffset), animated: true) }
            via = scrolls ? "emulated" : "emulated-list"
        }
        await measure("round=\(round) via=statusbar-\(via) before=[\(before)]", newest: known)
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
        let before = spillLabel()
        list.control.scrollToTop()
        await measure("round=\(round) via=pill count=\(shown) before=[\(before)]", newest: known)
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
        var path: [String] = []
        var nextMark = 0.0
        while Date().timeIntervalSince(t0) < 60 {
            let t = Date().timeIntervalSince(t0)
            if t >= nextMark {
                path.append("\(String(format: "%.1f", t)):\(Int(table.contentOffset.y - topOffset))")
                nextMark += 0.5
            }
            if !list.control.jumpingToTop, abs(table.contentOffset.y - topOffset) < 1, first() != nil {
                landed = Date().timeIntervalSince(t0)
                break
            }
            await pause(1.0 / 60)
        }
        guard let landed, let start = first() else {
            note("MEMCAP-SLIDE \(label) landed=no atTop=\(list.control.atTop) offTop=\(Int(table.contentOffset.y - topOffset)) first=\(first()?.id ?? "none") \(spillLabel()) path=[\(path.suffix(30).joined(separator: " "))]")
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
        note("MEMCAP-SLIDE \(label) landed=\(String(format: "%.2f", landed))s newestShownAfter=\(f(newestAt))s atTopAfter=\(f(atTopAt))s knownNewest=stress-live-\(known) after=[\(spillLabel())] maxSlide=\(String(format: "%.1f", max(offsetSlide, rowSlide)))pt offsetSlide=\(String(format: "%.1f", offsetSlide)) rowSlide=\(String(format: "%.1f", rowSlide)) firstRow=\(firstLabel) firstRowDisplaced=\(displaced) liveArrivals=\(arrivals) n=\(samples) changes=[\(trail.joined(separator: " "))]")
        await pause(1)
    }
}
#endif
