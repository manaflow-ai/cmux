#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// A scroll from code (VoiceOver's three-finger swipe, an auto-scroller, the list rig) is the reader's
/// as a finger's is (I7-5): the list reports the row being read, so a windowed model moves its window
/// with it and the rows past it come back from disk, and the list stops following its newest row, so
/// a row that arrives at the top keeps the reader in place.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListCodeScrollWindowTests {
    struct Row: Identifiable, Equatable, Sendable, Codable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)")
                .font(.body)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @MainActor final class Source: PagedListSource {
        let rows: [Row]
        init(rows: [Row]) { self.rows = rows }
        func firstPageNow() -> PagedListPage<Row>? { PagedListPage(items: rows, nextCursor: nil) }
        func page(after cursor: String?) async throws -> PagedListPage<Row> { PagedListPage(items: cursor == nil ? rows : [], nextCursor: nil) }
    }

    /// The spill's answers, held for the test's frame to run on the main thread (``Host/frame()``): the
    /// test turns the main thread itself and never suspends, so neither the main queue nor a block posted
    /// to the main run loop is a delivery it can count on (cfe47955, the whole CmuxMobileShellTests
    /// target at once: the first read never landed in 3 s). Each answer's queue time is kept for the
    /// stall message.
    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [(posted: Date, run: @Sendable () -> Void)] = []
        private(set) var posted = 0
        private(set) var ran = 0
        private(set) var lastPosted: Date?

        func post(_ answer: @escaping @Sendable () -> Void) {
            lock.lock()
            answers.append((posted: Date(), run: answer))
            posted += 1
            lastPosted = Date()
            lock.unlock()
        }

        /// Runs every answer posted so far, on the caller's (the main) thread.
        func drain() {
            lock.lock()
            let due = answers
            answers.removeAll()
            ran += due.count
            lock.unlock()
            for answer in due { answer.run() }
        }

        var counts: (posted: Int, ran: Int, last: Date?) {
            lock.lock()
            defer { lock.unlock() }
            return (posted, ran, lastPosted)
        }
    }

    /// The controller wired to a windowed model as ``PagedList`` wires it: the row being read, the
    /// read-ahead at both edges, and the model's rows shown after each change.
    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let model: PagedListModel<Row>
        let source: Source
        let inbox = Inbox()
        var list: PagedListCollectionView { controller.collectionView }
        private var shown: [Int] = []

        init(rows: Int, window size: Int) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 100, width: 402, height: 620))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            source = Source(rows: (0 ..< rows).map { Row(id: $0) })
            // The spill's answers wait in the test's inbox for its next frame: this test turns the main
            // thread from the main actor (a main-queue job), where Core Foundation doesn't drain the main
            // queue, so the app's `DispatchQueue.main.async` never landed a read here (fleet 8a5ceca7),
            // and a block posted to the main run loop didn't land either with the whole test target
            // running (cfe47955: the reader waited at row 185 of 57...199 for 3 s).
            let inbox = inbox
            model = PagedListModel(direction: .down, source: source, memory: .window(size), deliver: { inbox.post($0) })
            let model = model
            controller.onReading = { model.reading($0) }
            controller.loadMore = { Task { await model.loadMore() } }
            controller.loadNewer = { model.loadNewer() }
            show()
        }

        isolated deinit {
            window.isHidden = true
        }

        /// The model's rows, when they changed.
        func show() {
            let ids = model.items.map(\.id)
            guard ids != shown || controller.applies == 0 else { return }
            shown = ids
            controller.update(items: model.items, edge: model.edge, newerEdge: model.newerEdge)
        }

        /// One display frame: the model's disk reads land (the spill answers on the main run loop,
        /// ``Host/init``; `loadMore`'s task needs no turn here: the first page is the whole list),
        /// the list shows its rows and lays out. The run loop turns
        /// here and the test never suspends, as in the other PagedList suites: an `await` per frame
        /// gave the main actor to the suites running beside it in a full kit run, about 4.7 s a step
        /// (fleet dac49ea1, ultra1-guest).
        func frame() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            inbox.drain()
            show()
            list.layoutIfNeeded()
            CATransaction.flush()
        }

        /// Row `id`'s top in the window. Every section: once the window leaves the newest rows, the
        /// newer edge's spinner is the first section.
        func top(_ id: Int) -> CGFloat? {
            for section in 0 ..< list.numberOfSections {
                for item in 0 ..< list.numberOfItems(inSection: section) {
                    let path = IndexPath(item: item, section: section)
                    guard controller.rowID(at: path) == id, let attributes = list.layoutAttributesForItem(at: path) else { continue }
                    return list.convert(attributes.frame.origin, to: nil).y
                }
            }
            return nil
        }

        /// The first row whose top is in view.
        func reading() -> Int? {
            let top = list.contentOffset.y + list.adjustedContentInset.top
            return list.indexPathsForVisibleItems.sorted().first { path in
                (list.layoutAttributesForItem(at: path)?.frame.minY ?? -1) >= top - 0.5
            }.flatMap { controller.rowID(at: $0) }
        }
    }

    /// 2,000 rows, a window of 200, scrolled from code 300 pt at a time with no finger: the list reaches
    /// the last row, never holds more than the window, and a row that arrives at the top mid-way keeps
    /// the row being read in place.
    @Test func aScrollFromCodeReadsAWindowedListToItsEnd() throws {
        let rows = 2000
        let size = 200
        let host = Host(rows: rows, window: size)
        for _ in 0 ..< 6 { host.frame() }
        var arrivedAt: Int?
        var steps = 0
        var held = 0
        var stalled = 0
        var progressed = Date()
        // Each wait at the end of the rows in memory: from the step the reader reaches the bottom of
        // the content with rows still to come, to the frame the window's next rows land (the
        // reader's view of a window read: a spinner meanwhile).
        var waits: [Double] = []
        var waiting: (since: Date, last: Int)?
        func waitSummary() -> String {
            let sorted = waits.sorted()
            let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2] * 1000
            let max = (sorted.last ?? 0) * 1000
            let open = waiting.map { String(format: ", one still waiting %.0f ms", Date().timeIntervalSince($0.since) * 1000) } ?? ""
            // Answers the spill posted and the frames ran: posted == ran with a wait open means the spill
            // itself had not answered (its queue), not that the answer was lost on the way.
            let inbox = host.inbox.counts
            let last = inbox.last.map { String(format: ", last %.0f ms ago", Date().timeIntervalSince($0) * 1000) } ?? ""
            return String(format: "window waits n=%ld p50=%.0f ms max=%.0f ms", sorted.count, p50, max) + open
                + ", spill answers posted \(inbox.posted) ran \(inbox.ran)\(last)"
        }
        var furthest = -1
        // Its own budget inside the suite's minute: a slow or stuck run stops and says where.
        let started = Date()
        var trace: [String] = []
        func note() {
            let first = host.model.items.first?.id ?? -1
            let last = host.model.items.last?.id ?? -1
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let c = host.controller
            let line = "#\(steps) \(ms)ms y=\(Int(host.list.contentOffset.y)) h=\(Int(host.list.contentSize.height)) read=\(host.reading() ?? -1) model=\(first)...\(last) applies=\(c.applies) full=\(c.fullApplies) edits=\(c.membershipApplies) restores=\(c.restores) follows=\(c.followsNewest) newer=\(host.model.newerEdge) unseen=\(host.model.unseenNewest)"
            trace.append(line)
        }
        // Stuck: no row read further down for 3 s. At the end of the rows in memory the reader waits for
        // the next ones from disk, as a person waits on the spinner (the combined build's spill took
        // longer than 20 quick steps: fleet 104d14fb stopped at row 185 of 199 at the bottom).
        while steps < 4000, Date().timeIntervalSince(progressed) < 3, Date().timeIntervalSince(started) < 40 {
            steps += 1
            let maxY = host.list.contentSize.height + host.list.adjustedContentInset.bottom - host.list.bounds.height
            host.list.setContentOffset(CGPoint(x: 0, y: min(maxY, host.list.contentOffset.y + 300)), animated: false)
            host.frame()
            let lastShown = host.model.items.last?.id ?? -1
            if let wait = waiting, lastShown > wait.last {
                waits.append(Date().timeIntervalSince(wait.since))
                waiting = nil
            }
            let bottom = host.list.contentSize.height + host.list.adjustedContentInset.bottom - host.list.bounds.height
            if waiting == nil, host.list.contentOffset.y >= bottom - 1, lastShown < rows - 1 {
                waiting = (Date(), lastShown)
            }
            // No row read further down than any before for 3 s: the scroll is stuck (the list put it
            // back, jumps back and forth, or the window never moved). Stop and say where.
            let now = host.reading() ?? -1
            stalled = now > furthest ? 0 : stalled + 1
            if now > furthest { progressed = Date() }
            furthest = max(furthest, now)
            if steps % 25 == 0 || stalled == 1 { note() }
            held = max(held, host.model.items.count, host.list.numberOfItems(inSection: 0))
            if host.top(rows - 1) != nil, host.model.edge == .end { break }
            // Mid-way, the list rested and read: a row arrives at the newest end, above the reader.
            if arrivedAt == nil, host.reading().map({ $0 > rows / 2 }) == true {
                let reading = try #require(host.reading())
                let before = try #require(host.top(reading))
                note()
                host.model.receiveNewest([Row(id: 10000)])
                note()
                var afterFrames: [CGFloat?] = []
                for _ in 0 ..< 4 {
                    host.frame()
                    afterFrames.append(host.top(reading))
                    note()
                }
                arrivedAt = steps
                // Where the row read went, frame by frame (nil: no longer in the list).
                let moves = afterFrames.map { $0.map { String(format: "%.1f", $0 - before) } ?? "gone" }.joined(separator: ",")
                let path = trace.suffix(8).joined(separator: " | ")
                let gone = "row \(reading) after the arrival, by frame: \(moves); \(path)"
                guard let after = afterFrames.last ?? nil else {
                    Issue.record("\(gone)")
                    break
                }
                #expect(abs(after - before) <= 0.5, "\(gone)")
                #expect(!host.controller.followsNewest, "the list still followed its newest row after a scroll from code")
            }
        }
        note()
        let summary = "PLWINDOW \(waitSummary()), \(steps) steps, \(Int(Date().timeIntervalSince(started) * 1000)) ms"
        print(summary)
        Attachment.record(summary, named: "plwindow-waits.txt")
        let path = trace.suffix(30).joined(separator: " | ")
        let stop = "\(waitSummary()); stopped at row \(host.reading() ?? -1) (furthest \(furthest)) after \(steps) steps, \(stalled) steps and \(String(format: "%.1f", Date().timeIntervalSince(progressed))) s without progress, \(Int(Date().timeIntervalSince(started))) s: \(path)"
        #expect(host.top(rows - 1) != nil, "\(stop)")
        #expect(held <= size, "held \(held) rows, more than the window of \(size)")
        #expect(arrivedAt != nil, "the scroll never passed the middle")
    }
}
#endif
