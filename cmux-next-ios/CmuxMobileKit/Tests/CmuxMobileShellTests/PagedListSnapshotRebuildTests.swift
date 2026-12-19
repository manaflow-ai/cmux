#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// What an update costs the data source: a page that lands at the older end, a row that arrives at
/// the newest one or an edge that changes state changes the snapshot the list shows in place, never
/// a whole new one of every section and row (the sections stress load built and diffed about 3000
/// rows 23 times a second, 7 ms each). And whatever changed in place, the list shows what it was given.
@MainActor
@Suite(.serialized) struct PagedListSnapshotRebuildTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var text = ""
    }

    struct RowView: View {
        let row: Row
        var body: some View { Text("Row \(row.id) \(row.text)").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading) }
    }

    @MainActor final class Host {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }

        init(direction: PagedListDirection) {
            let root = UIViewController()
            window.rootViewController = root
            controller = PagedListController(direction: direction, appearance: .plain, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(Color.clear.frame(height: 40)) })
            controller.animatesNewest = false
            controller.collectionView.frame = root.view.bounds
            root.view.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
        }

        /// Lets two display frames run: an update a frame held back shows.
        func nextFrame() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        }

        /// The rows' sections the list shows, top to bottom, with their rows.
        func shown() -> [[Int]] {
            var sections: [[Int]] = []
            for section in 0 ..< list.numberOfSections {
                let rows = (0 ..< list.numberOfItems(inSection: section)).compactMap { controller.rowID(at: IndexPath(item: $0, section: section)) }
                if !rows.isEmpty { sections.append(rows) }
            }
            return sections
        }
    }

    /// Sections of up to 8 rows keyed by `id / 8`, as the lab's sections load groups them.
    static func grouped(_ ids: [Int]) -> [PagedListSection<Row>] {
        var sections: [PagedListSection<Row>] = []
        var run: [Row] = []
        for id in ids {
            if let last = run.last, last.id / 8 != id / 8 {
                sections.append(PagedListSection("s\(last.id / 8)", items: run, header: "S\(last.id / 8)"))
                run = []
            }
            run.append(Row(id: id))
        }
        if let last = run.last { sections.append(PagedListSection("s\(last.id / 8)", items: run, header: "S\(last.id / 8)")) }
        return sections
    }

    /// Ten pages land at the older end of an `.up` list (on top) and a `.down` one (below): one whole
    /// snapshot, the first; each page changes the shown one.
    @Test(arguments: [PagedListDirection.up, .down]) func pagesLandingBuildOneWholeSnapshot(direction: PagedListDirection) {
        let host = Host(direction: direction)
        defer { host.window.isHidden = true }
        // Newest first; an `.up` list shows its oldest row on top.
        var newestFirst = Array((1000 - 30 ..< 1000).reversed())
        func topToBottom() -> [Int] { direction == .up ? newestFirst.reversed() : newestFirst }
        host.controller.update(items: topToBottom().map { Row(id: $0) }, edge: .more)
        host.nextFrame()
        for page in 1 ... 10 {
            let oldest = newestFirst.last!
            newestFirst += (oldest - 30 ..< oldest).reversed()
            host.controller.update(items: topToBottom().map { Row(id: $0) }, edge: page == 10 ? .end : .more)
            host.nextFrame()
            #expect(host.shown() == [topToBottom()])
        }
        #expect(host.controller.fullSnapshots <= 1, "\(host.controller.fullSnapshots) whole snapshots for 10 pages")
    }

    /// The same in sections (each page brings new sections), with a row arriving at the newest end
    /// and an edge changing state between pages.
    @Test func sectionPagesAndArrivalsBuildOneWholeSnapshot() {
        let host = Host(direction: .up)
        defer { host.window.isHidden = true }
        var ids = Array(970 ..< 1000)
        var newest = 1000
        host.controller.update(sections: Self.grouped(ids), edge: .more)
        host.nextFrame()
        for _ in 1 ... 10 {
            host.controller.update(sections: Self.grouped(ids), edge: .loading)
            host.nextFrame()
            let oldest = ids[0]
            ids.insert(contentsOf: oldest - 30 ..< oldest, at: 0)
            host.controller.update(sections: Self.grouped(ids), edge: .more)
            host.nextFrame()
            ids.append(newest)
            newest += 1
            host.controller.update(sections: Self.grouped(ids), edge: .more)
            host.nextFrame()
            #expect(host.shown() == Self.grouped(ids).map { $0.items.map(\.id) })
        }
        #expect(host.controller.fullSnapshots <= 1, "\(host.controller.fullSnapshots) whole snapshots for 10 pages and 10 arrivals")
    }

    /// Any change, in place or whole: rows inserted, removed and moved between sections, sections
    /// that come, go, split or change order, edges that show or hide. The list shows what it was given.
    @Test func everyKindOfChangeShowsWhatItWasGiven() {
        var rng = SystemRandomNumberGenerator()
        for direction in [PagedListDirection.up, .down] {
            let host = Host(direction: direction)
            defer { host.window.isHidden = true }
            var ids = Array(500 ..< 560)
            var next = 1000
            let edges: [PagedListEdge] = [.more, .loading, .failed("x"), .end]
            for step in 0 ..< 300 {
                switch Int.random(in: 0 ..< 7, using: &rng) {
                case 0: ids.insert(contentsOf: ids[0] - 8 ..< ids[0], at: 0)
                case 1: ids.append(next); next += 1
                case 2: if ids.count > 4 { ids.remove(at: Int.random(in: 0 ..< ids.count, using: &rng)) }
                case 3: if ids.count > 4 {
                    let id = ids.remove(at: Int.random(in: 0 ..< ids.count, using: &rng))
                    ids.insert(id, at: Int.random(in: 0 ... ids.count, using: &rng))
                }
                case 4: ids.insert(next, at: Int.random(in: 0 ... ids.count, using: &rng)); next += 1
                case 5: if ids.count > 16 { ids.removeFirst(8) }
                default: ids.shuffle(using: &rng)
                }
                // A page below the oldest row can bring one already shown: a source sends each row once.
                var seenRows = Set<Int>()
                ids = ids.filter { seenRows.insert($0).inserted }
                // A row moved alone, or a shuffle, can leave the same key twice (the list shows the first).
                var given = Self.grouped(ids)
                var seen = Set<String>()
                given = given.filter { seen.insert($0.id).inserted }
                host.controller.update(sections: given, edge: edges[step % edges.count], newerEdge: step % 5 == 0 ? .more : .end)
                host.nextFrame()
                #expect(host.shown() == given.map { $0.items.map(\.id) }.filter { !$0.isEmpty }, "step \(step), \(direction)")
            }
        }
    }

    /// Ten updates inside one display frame, each with a row more at the newest end (the stress
    /// source's ticks, and SwiftUI handing the list its sections again between them): one snapshot
    /// reaches the data source that frame, and the last update shows on the next, never one diff and
    /// layout of the whole list per update.
    @Test func updatesInsideOneFrameApplyOnce() {
        let host = Host(direction: .up)
        defer { host.window.isHidden = true }
        var ids = Array(0 ..< 30)
        host.controller.update(sections: Self.grouped(ids), edge: .more)
        host.nextFrame()
        let before = host.controller.applies
        for _ in 0 ..< 10 {
            ids.append(ids.last! + 1)
            host.controller.update(sections: Self.grouped(ids), edge: .more)
        }
        #expect(host.controller.applies - before == 1, "\(host.controller.applies - before) applies for 10 updates in one frame")
        host.nextFrame()
        #expect(host.shown() == Self.grouped(ids).map { $0.items.map(\.id) }, "the frame after did not show the last update")
        #expect(host.controller.applies - before == 2, "\(host.controller.applies - before) applies: the held-back update showed more than once")
    }
}
#endif
