#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// A source whose rows are already on the phone (a store's drafts, the app's workspaces, a call's
/// captions) gives its first page synchronously (``PagedListSource/firstPageNow()``): the model is
/// loaded before any task runs, and the screen's first layout pass draws the rows, never the
/// "Loading…" spinner a sheet would show while it slides up (verify/paged-list.md, "A first page on
/// hand"). A source that reads over the network keeps the async first page.
@MainActor
@Suite(.serialized) struct PagedListFirstPageTests {
    struct Row: Identifiable, Equatable, Sendable, Codable {
        let id: Int
        var text = ""
    }

    static func rows(_ count: Int) -> [Row] { (0 ..< count).map { Row(id: $0, text: "Row \($0)") } }

    /// Rows on the phone: the first page now, and the same page (or what the store holds then) when
    /// the model reads it again.
    @MainActor final class LocalSource: PagedListSource {
        var rows: [Row]
        var cursor: String?
        var reads: [String] = []
        /// A read of the first page waits until `release()` (a refresh in flight).
        var holdsFirstRead = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(rows: [Row], cursor: String? = nil) {
            self.rows = rows
            self.cursor = cursor
        }

        func firstPageNow() -> PagedListPage<Row>? { PagedListPage(items: rows, nextCursor: cursor) }

        func page(after cursor: String?) async throws -> PagedListPage<Row> {
            reads.append(cursor ?? "first")
            if cursor == nil, holdsFirstRead { await withCheckedContinuation { waiting.append($0) } }
            return cursor == nil ? PagedListPage(items: rows, nextCursor: self.cursor) : PagedListPage(items: [], nextCursor: nil)
        }

        func release() {
            holdsFirstRead = false
            waiting.forEach { $0.resume() }
            waiting = []
        }

        func waitUntilHeld() async {
            for _ in 0 ..< 1000 where waiting.isEmpty { await Task.yield() }
        }
    }

    /// A source that reads over the network: no first page on hand.
    @MainActor final class RemoteSource: PagedListSource {
        let rows: [Row]
        var reads = 0
        init(rows: [Row]) { self.rows = rows }
        func page(after cursor: String?) async throws -> PagedListPage<Row> {
            reads += 1
            return PagedListPage(items: rows, nextCursor: nil)
        }
    }

    @Test func aSourceWithItsFirstPageOnHandStartsLoaded() {
        let source = LocalSource(rows: Self.rows(100), cursor: "older")
        let model = PagedListModel(direction: .down, source: source)
        // No await: nothing has run but the model's init.
        #expect(model.phase == .loaded)
        #expect(model.items == Self.rows(100))
        #expect(model.edge == .more, "the page's cursor reads older rows later")
        #expect(model.newerEdge == .end)
        #expect(model.total == 100)
        #expect(source.reads.isEmpty, "the first page came from firstPageNow, not a read")
    }

    @Test func anEmptyFirstPageOnHandShowsTheEmptyStateNotTheSpinner() {
        let model = PagedListModel(direction: .down, source: LocalSource(rows: []))
        #expect(model.phase == .loaded)
        #expect(model.items.isEmpty)
        #expect(model.edge == .end, "no rows and no cursor: the list is empty, not loading")
    }

    /// The screen's `.task` still reads the first page: it lands over the rows shown, as a refresh
    /// does, and the list never goes back to its loading state.
    @Test func theFirstReadLandsOverTheRowsAsARefresh() async {
        let source = LocalSource(rows: Self.rows(20))
        source.holdsFirstRead = true
        let model = PagedListModel(direction: .down, source: source)
        let read = Task { await model.loadFirst() }
        await source.waitUntilHeld()
        #expect(model.phase == .loaded, "a read over rows shown is a refresh")
        #expect(model.refreshing)
        #expect(model.items == Self.rows(20))
        // The store changed after the sheet opened: a new draft at the top.
        source.rows.insert(Row(id: 500, text: "New"), at: 0)
        source.release()
        await read.value
        #expect(model.phase == .loaded)
        #expect(!model.refreshing)
        #expect(model.items.map(\.id) == [500] + Array(0 ..< 20))
        #expect(source.reads == ["first"])
    }

    /// A windowed model holds only its window of the page in memory; the rest goes to disk, as
    /// with any page it reads.
    @Test func aWindowedModelHoldsOnlyItsWindowOfTheFirstPage() {
        let model = PagedListModel(direction: .down, source: LocalSource(rows: Self.rows(1000)), memory: .window(300))
        #expect(model.phase == .loaded)
        #expect(model.total == 1000)
        // The rows shown; the rest of the window is read ahead past them (I9-4).
        #expect(model.items.count == 300 - PagedListMemory.readAhead(window: 300))
        #expect(model.items.first?.id == 0)
        #expect(model.valuesInMemory <= 300)
        #expect(model.newerEdge == .end, "the newest rows are in the window")
        #expect(model.edge == .more, "older rows wait on disk")
    }

    /// The `.up` list (a transcript, captions) starts at its newest row the same way.
    @Test func anUpListStartsLoadedWithItsNewestAtTheBottom() {
        let model = PagedListModel(direction: .up, source: LocalSource(rows: Self.rows(10)))
        #expect(model.phase == .loaded)
        #expect(model.items.last?.id == 0, "newest at the bottom")
    }

    @Test func aRemoteSourceStillLoadsFromTheScreensTask() async {
        let source = RemoteSource(rows: Self.rows(5))
        let model = PagedListModel(direction: .down, source: source)
        #expect(model.phase == .loading)
        #expect(model.items.isEmpty)
        #expect(source.reads == 0)
        await model.loadFirst()
        #expect(model.phase == .loaded)
        #expect(model.items == Self.rows(5))
    }

    /// The screen: its first layout pass, before any run loop turn (a task, the first page's read),
    /// already holds the rows of a source with its first page on hand; a remote source's screen
    /// shows the loading state there (no list yet).
    @Test func theScreensFirstLayoutPassDrawsTheRows() {
        let local = PagedListModel(direction: .down, source: LocalSource(rows: Self.rows(100)))
        let localItems = Self.firstLayoutItems(local)
        #expect(localItems != nil, "the first layout pass draws the list, not the loading state")
        #expect((localItems ?? 0) >= 100, "every row of the first page is in the list: \(localItems ?? -1)")

        let remote = PagedListModel(direction: .down, source: RemoteSource(rows: Self.rows(100)))
        #expect(Self.firstLayoutItems(remote) == nil, "a remote source's first frame is the loading state")
    }

    /// The items in the list after one layout pass of a fresh window (nil: no list drawn).
    static func firstLayoutItems(_ model: PagedListModel<Row>) -> Int? {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: PagedList(model) { row in
            Text(row.text).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        } empty: {
            Text("Nothing here")
        })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        guard let list = collectionView(in: window) else { return nil }
        return (0 ..< list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
    }

    static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews {
            if let list = collectionView(in: child) { return list }
        }
        return nil
    }
}
#endif
