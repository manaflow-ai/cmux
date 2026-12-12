// DEBUG and Demo builds only: the Workspaces paging matrix (verify/paging-matrix/README.md).
#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileWorkspaces
import Darwin
import OSLog
import UIKit

/// The Workspaces list on screen after a whole-list read the Mac changed under (`PagingMatrix`):
/// for each change, each point of the read it lands at, and each path (live pages, the read before
/// snapshots; snapshot pages and the catch-up), a fresh fake Mac (`PagingMatrixMac`) is read through
/// the real `WorkspaceSync` into the real store and list, with the reader parked mid-list while the
/// pages come. Then, on screen:
///
/// - gaps: rows the Mac has that the list does not;
/// - duplicates: a store write that held a row twice;
/// - order errors: rows of the Mac-order section off its longest run in the Mac's order;
/// - stale: rows the list holds that the Mac closed, and rows drawn with a title or a Needs You
///   state the Mac no longer has (every row drawn: the list is swept top to bottom);
/// - mismatch: any of those;
/// - viewport jumps: frames the parked reader moved on screen (`ListReaderWatch`, over 0.5 pt);
/// - flashes: rows the Mac kept throughout that the list showed, then left out, then showed again.
///
/// Launch environment: `CMUX_MOBILE_PAGING_MATRIX=all` (or `change:point:path` cells, comma
/// separated; path `live` or `snapshot`), `CMUX_MOBILE_LIST_COUNT` (default 3,500),
/// `CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1`. The result: `Library/Caches/paging-matrix.json`, a
/// `PAGING-MATRIX result` log line, and one `PAGING-MATRIX |` table line per cell.
@MainActor
final class WorkspacesPagingMatrixRig {
    struct Cell: Equatable {
        var change: PagingMatrix.Change
        var point: PagingMatrix.Point
        var snapshots: Bool
        var name: String { "\(change.rawValue):\(point.rawValue):\(snapshots ? "snapshot" : "live")" }
    }

    struct Result: Codable {
        var change: String
        var point: String
        var path: String
        var settled: Bool
        var gaps = 0
        var duplicates = 0
        var orderErrors = 0
        var stale = 0
        var mismatch = 0
        var viewportJumps = 0
        var maxShift = 0.0
        /// Display frames the jump probe counted with the reader parked (0: the probe saw nothing).
        var jumpSamples = 0
        var flashes = 0
        var rows = 0
        var drawn = 0
        var seconds = 0.0
        var detail = ""
        /// The list between the batch and the next page (`PagingMatrixRun.Mid`); nil when the read
        /// ended before it was looked at, or the rig did not hold the pages (`CMUX_MOBILE_PAGING_HOLD`).
        var mid: PagingMatrixRun.Mid?
        var clean: Bool {
            gaps + duplicates + orderErrors + stale + mismatch + viewportJumps + flashes == 0 && settled && mid?.clean != false
        }
    }

    private let shell: ShellModel
    private let cells: [Cell]
    private let count: Int
    private let exitsWhenDone: Bool
    private let macID = "mac-studio"
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "frames")
    private static let prefix = "ws.pm-ws-"
    /// Rows the list showed in this cell, rows an apply left out after showing them, and whether the
    /// reader is parked.
    private var shownEver: Set<String> = []
    private var leftOut: Set<String> = []
    private var parked = false
    /// Frames the park waited for the list to draw still, and the rows listed when the reader was parked (the rest came after).
    private var parkWaitFrames = 0
    /// What the watch counted before the reader was parked again (its row closed), and how often that happened.
    private var heldShifted = 0
    private var heldSamples = 0
    private var heldMaxShift = 0.0
    private var reparks = 0
    private var parkedAtRows = 0
    private var tourRun: PagingMatrixRun?

    static func configured(shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> WorkspacesPagingMatrixRig? {
        guard let asked = environment["CMUX_MOBILE_PAGING_MATRIX"], !asked.isEmpty else { return nil }
        var cells: [Cell] = []
        if asked == "all" {
            for change in PagingMatrix.Change.allCases {
                for point in PagingMatrix.Point.allCases {
                    for snapshots in [false, true] { cells.append(Cell(change: change, point: point, snapshots: snapshots)) }
                }
            }
        } else {
            for spec in asked.split(separator: ",") {
                let parts = spec.split(separator: ":").map(String.init)
                guard parts.count == 3, let change = PagingMatrix.Change(rawValue: parts[0]),
                      let point = PagingMatrix.Point(rawValue: parts[1]) else { continue }
                cells.append(Cell(change: change, point: point, snapshots: parts[2] == "snapshot"))
            }
        }
        guard !cells.isEmpty else { return nil }
        return WorkspacesPagingMatrixRig(shell: shell, cells: cells,
                                         count: environment["CMUX_MOBILE_LIST_COUNT"].flatMap(Int.init) ?? 3500,
                                         exitsWhenDone: environment["CMUX_MOBILE_LIST_EXIT_WHEN_DONE"] == "1")
    }

    private init(shell: ShellModel, cells: [Cell], count: Int, exitsWhenDone: Bool) {
        self.shell = shell
        self.cells = cells
        self.count = count
        self.exitsWhenDone = exitsWhenDone
    }

    private var list: UICollectionView? { ListApplyProbe.shared.listView["workspaces"]?() as? UICollectionView }

    func run() async {
        // Every row in the list's data source: the whole list is checked, not a window of it.
        WorkspacesListPages.benchShowsAll = true
        shell.tab = .workspaces
        // The mock store's own rows of this Mac go; other Macs' rows stay (they are never counted).
        shell.store.replaceWorkspaces(macID: macID, with: [])
        try? await Task.sleep(for: .seconds(2))
        var results: [Result] = []
        log.notice("PAGING-MATRIX | change | point | path | gaps | duplicates | order errors | stale | mismatch | viewport jumps | flashes | rows | s |")
        for cell in cells {
            let result = await measure(cell)
            results.append(result)
            log.notice("PAGING-MATRIX | \(result.change, privacy: .public) | \(result.point, privacy: .public) | \(result.path, privacy: .public) | \(result.gaps, privacy: .public) | \(result.duplicates, privacy: .public) | \(result.orderErrors, privacy: .public) | \(result.stale, privacy: .public) | \(result.mismatch, privacy: .public) | \(result.viewportJumps, privacy: .public) | \(result.flashes, privacy: .public) | \(result.rows, privacy: .public) | \(String(format: "%.1f", result.seconds), privacy: .public) | \(result.detail, privacy: .public)")
            if let mid = result.mid {
                log.notice("PAGING-MID | \(result.change, privacy: .public) | \(result.point, privacy: .public) | \(result.path, privacy: .public) | live \(mid.live, privacy: .public) | shown \(mid.shown, privacy: .public) | closed \(mid.closed, privacy: .public) | stale \(mid.stale, privacy: .public) | duplicates \(mid.duplicates, privacy: .public) | missing \(mid.missing, privacy: .public) | order \(mid.orderErrors, privacy: .public) |")
            }
        }
        let snapshotClean = results.filter { $0.path == "snapshot" }.allSatisfy(\.clean)
        let summary: [String: Any] = ["count": count, "cells": results.count, "snapshotClean": snapshotClean,
                                      "controlCellsWithErrors": results.filter { $0.path == "live" && !$0.clean }.count]
        if let data = try? JSONEncoder().encode(results),
           let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? data.write(to: caches.appendingPathComponent("paging-matrix.json"))
        }
        log.notice("PAGING-MATRIX result \(String(describing: summary), privacy: .public)")
        // For a UI test: the cells as JSON on an invisible element, then the Darwin notification.
        if let list, let window = list.window {
            let label = UILabel(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            label.isAccessibilityElement = true
            label.accessibilityIdentifier = "list.paging.matrix"
            label.textColor = .clear
            label.isUserInteractionEnabled = false
            label.accessibilityLabel = (try? JSONEncoder().encode(results)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            window.addSubview(label)
        }
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.paging-matrix.done" as CFString), nil, nil, true)
        if tourRun == nil { WorkspacesListPages.benchShowsAll = false }
        if exitsWhenDone { exit(snapshotClean ? 0 : 1) }
    }

    private func dataSourceIDs() -> (all: [String], sections: [String: [String]]) {
        guard let list, let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> else { return ([], [:]) }
        let snapshot = source.snapshot()
        var sections: [String: [String]] = [:]
        var all: [String] = []
        for section in snapshot.sectionIdentifiers {
            let rows = snapshot.itemIdentifiers(inSection: section).filter { $0.hasPrefix(Self.prefix) }
            sections[section] = rows
            all += rows
        }
        return (all, sections)
    }

    private func measure(_ cell: Cell) async -> Result {
        let started = ProcessInfo.processInfo.systemUptime
        var result = Result(change: cell.change.rawValue, point: cell.point.rawValue, path: cell.snapshots ? "snapshot" : "live",
                            settled: false)
        let store = shell.store
        store.replaceWorkspaces(macID: macID, with: [])
        try? await Task.sleep(for: .milliseconds(500))
        // Rows the list showed, and each apply's rows that are gone (counted against the Mac's kept rows at the end).
        shownEver = []
        leftOut = []
        parked = false
        heldShifted = 0
        heldSamples = 0
        heldMaxShift = 0
        reparks = 0
        ListApplyProbe.shared.onApply = { [weak self] name in
            guard let self, name == "workspaces" else { return }
            let now = Set(self.dataSourceIDs().all)
            self.leftOut.formUnion(self.shownEver.subtracting(now))
            self.shownEver.formUnion(now)
        }
        let watch = ListReaderWatchProbe(name: "workspaces") { [weak self] in self?.list }
        watch.showsLabel = false
        watch.start()
        let environment = ProcessInfo.processInfo.environment
        // (A tour is driven by the test's own scrolling: nothing parks the reader.)
        let tour = environment["CMUX_MOBILE_PAGING_TOUR"] == "1"
        let run = PagingMatrixRun(store: store, macID: macID, count: count, snapshots: cell.snapshots, change: cell.change,
                                  point: cell.point,
                                  pageDelay: environment["CMUX_MOBILE_PAGING_DELAY"].flatMap(Double.init) ?? 0.03,
                                  holdAfterBatch: environment["CMUX_MOBILE_PAGING_HOLD"].flatMap(Double.init) ?? 0,
                                  batchDelay: tour ? 3.5 : 0, quiet: tour)
        if tour {
            // The test's clock: the read starts at the second it named, and the list stays after it.
            tourRun = run
            if let at = environment["CMUX_MOBILE_PAGING_START_AT"].flatMap(Double.init) {
                let wait = at - Date().timeIntervalSince1970
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            }
        }
        // (Before the bind, which returns when the whole list is read: these act while it is read.)
        if tour, environment["CMUX_MOBILE_PAGING_TOUR_END"] == "1" {
            // Three seconds after the Mac's change the reader goes to the end of the rows read so
            // far, and stays at the end as pages land for a while.
            Task { @MainActor [weak self] in
                while !Task.isCancelled, await run.firedAt == nil { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .seconds(3))
                for step in 0..<45 {
                    guard let list = self?.list else { return }
                    list.layoutIfNeeded()
                    let end = max(-list.adjustedContentInset.top,
                                  list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
                    list.setContentOffset(CGPoint(x: 0, y: end), animated: step == 0)
                    try? await Task.sleep(for: .milliseconds(step == 0 ? 700 : 200))
                }
            }
        }
        // Park the reader mid-list once the first pages show: rows change above it while the rest come.
        let parking = Task { @MainActor [weak self] in
            while !tour, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
                guard let self, let list = self.list, let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String>
                else { continue }
                let ids = self.dataSourceIDs().all
                if self.parked {
                    // The Mac closed the reader's row and the rows around it: the list is back at
                    // its top, where nothing is measured. What was counted so far is kept, and the
                    // reader is parked again once 300 rows are listed.
                    guard list.contentOffset.y <= -list.adjustedContentInset.top + 1, ids.count >= 300 else { continue }
                    self.heldShifted += watch.watch.shiftedFrames
                    self.heldSamples += watch.watch.samples
                    self.heldMaxShift = max(self.heldMaxShift, Double(watch.watch.maxShift))
                    self.reparks += 1
                    self.parked = false
                }
                guard ids.count >= 300, let path = source.indexPath(for: ids[150]),
                      let frame = list.layoutAttributesForItem(at: path)?.frame else { continue }
                list.setContentOffset(CGPoint(x: 0, y: frame.minY - list.adjustedContentInset.top), animated: false)
                list.layoutIfNeeded()
                // The jump from the top to the reader's place is the rig's own move: an apply's
                // animation that was running at the top when it jumped goes on drawing for a few
                // frames (1 to 2.5 pt, measured). The reader is parked once the list has drawn
                // still for 5 frames in a row, and everything after that counts: the read goes on.
                var stillFrames = 0
                var waited = 0
                while stillFrames < 5, waited < 60, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(17))
                    waited += 1
                    stillFrames = (list.layer.animationKeys() ?? []).isEmpty ? stillFrames + 1 : 0
                }
                self.parkWaitFrames = waited
                self.parkedAtRows = self.dataSourceIDs().all.count
                watch.reset()
                self.parked = true
            }
        }
        await run.start()
        result.settled = await run.settle()
        result.mid = run.mid
        parking.cancel()
        // A few frames for the last apply to draw and the watch to see it.
        try? await Task.sleep(for: .milliseconds(400))
        result.viewportJumps = heldShifted + watch.watch.shiftedFrames
        result.maxShift = max(heldMaxShift, Double(watch.watch.maxShift))
        result.jumpSamples = heldSamples + watch.watch.samples
        if !parked, !tour { result.detail += " never-parked" }
        watch.stop()
        ListApplyProbe.shared.onApply = nil

        let mac = await run.macRows()
        let macIDs = mac.map { Self.rowID($0.key) }
        let macByID = Dictionary(uniqueKeysWithValues: zip(macIDs, mac))
        let initial = Set((1...count).map { Self.rowID("pm-ws-\($0)") })
        let kept = Set(macIDs).intersection(initial)
        // (A row the Mac moved may leave the part of the list read so far and come back with its page.)
        let moved = Set(await run.movedKeys().map { Self.rowID($0) })
        result.flashes = leftOut.intersection(kept).subtracting(moved).count
        result.duplicates = run.duplicateWrites

        let (shownIDs, sections) = dataSourceIDs()
        result.rows = shownIDs.count
        let shownSet = Set(shownIDs)
        result.gaps = macIDs.filter { !shownSet.contains($0) }.count
        let closed = shownIDs.filter { macByID[$0] == nil }
        // The Mac-order rows: every section but Needs You, in the order the list shows them.
        let ordered = sections.filter { $0.key != "needs" }.sorted { a, b in
            (shownIDs.firstIndex(of: a.value.first ?? "") ?? 0) < (shownIDs.firstIndex(of: b.value.first ?? "") ?? 0)
        }.flatMap(\.value)
        result.orderErrors = Self.offRun(ordered, rank: Dictionary(uniqueKeysWithValues: macIDs.enumerated().map { ($1, $0) }))
        // Every row drawn, top to bottom: its title and Needs You state against the Mac's.
        var drawn: [String: Workspace] = [:]
        if let list {
            // Self-sizing rows: the content height is an estimate that changes as rows are measured,
            // so the end is read again at every step, and the sweep stops only at the real bottom.
            var offset = -list.adjustedContentInset.top
            for _ in 0..<20_000 {
                let maxOffset = max(-list.adjustedContentInset.top,
                                    list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
                let at = min(offset, maxOffset)
                list.setContentOffset(CGPoint(x: 0, y: at), animated: false)
                list.layoutIfNeeded()
                for row in ListApplyProbe.shared.shownRows["workspaces"]?() ?? [] where row.id.hasPrefix(Self.prefix) {
                    if let workspace = row.value?.base as? Workspace { drawn[row.id] = workspace }
                }
                // At the bottom once the end no longer moves after this step's layout.
                let after = max(-list.adjustedContentInset.top,
                                list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
                if at >= after - 0.5 { break }
                offset = at + max(200, list.bounds.height - 100)
            }
            list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
        }
        result.drawn = drawn.count
        var wrong: [String] = []
        for (id, workspace) in drawn {
            guard let row = macByID[id] else { continue }
            if workspace.title != row.name || workspace.needsAttention != row.needsYou { wrong.append(id) }
        }
        let needsShown = Set(sections["needs"] ?? [])
        let needsWrong = mac.filter { needsShown.contains(Self.rowID($0.key)) != $0.needsYou }.count
        result.stale = closed.count + wrong.count + needsWrong
        let undrawn = shownIDs.filter { drawn[$0] == nil }.count
        result.mismatch = (result.gaps + result.duplicates + result.orderErrors + result.stale + undrawn) > 0 ? 1 : 0
        var detail: [String] = []
        if undrawn > 0 { detail.append("undrawn=\(undrawn)") }
        if let first = wrong.first, let row = macByID[first] {
            detail.append("first-stale=\(first) drawn=\(drawn[first]?.title ?? "") mac=\(row.name)")
        }
        if let first = closed.first { detail.append("first-closed-shown=\(first)") }
        if let gap = macIDs.first(where: { !shownSet.contains($0) }) { detail.append("first-gap=\(gap)") }
        if result.viewportJumps > 0 { detail.append(String(format: "max-shift=%.1fpt %@", result.maxShift, watch.watch.report)) }
        if parked { detail.append("parked-at-rows=\(parkedAtRows) park-wait-frames=\(parkWaitFrames) reparks=\(reparks)") }
        result.detail = detail.joined(separator: " ")
        // (A tour leaves the whole list on screen.)
        if !tour {
            await run.stop()
            store.replaceWorkspaces(macID: macID, with: [])
        }
        result.seconds = ProcessInfo.processInfo.systemUptime - started
        return result
    }

    /// The list's item id of a workspace (`WorkspacesListModel.rowID`).
    static func rowID(_ workspaceID: String) -> String { "ws.\(workspaceID)" }

    /// Rows off the longest run of `rows` in `rank`'s order (rows `rank` lacks are not counted).
    static func offRun(_ rows: [String], rank: [String: Int]) -> Int {
        var tails: [Int] = []
        var counted = 0
        for id in rows {
            guard let place = rank[id] else { continue }
            counted += 1
            var low = 0, high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if tails[mid] < place { low = mid + 1 } else { high = mid }
            }
            if low == tails.count { tails.append(place) } else { tails[low] = place }
        }
        return counted - tails.count
    }
}
#endif
